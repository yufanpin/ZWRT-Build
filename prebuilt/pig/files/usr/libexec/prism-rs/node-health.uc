// node-health.uc — Prism RS 节点健康守护
//
// 做三件事：
//  1) 真实拨号失败反馈：监听 mihomo 日志里的 503/504、TLS EOF、reset、timeout 等，
//     按当前出站链定位叶子节点，连续失败达到阈值后隔离 10 分钟并触发重选。
//  2) 可用性优先评分：隔离节点；对候选节点结合实时延迟、近期失败次数、
//     lite 测速结果里的丢包/抖动/高丢包标注，选出综合分最优节点；
//     通过控制器 PUT 策略组的 fixed 节点生效。
//  3) fallback 兜底：优选组没有可用候选时，自动切到 🇺🇸美国节点 / 🇭🇰香港节点 /
//     ♻️自动选择 等备用组；优选有健康候选后再自动切回。
//
// 状态文件：/etc/prism-rs/speedtest/node-health.json（持久化，重启不丢隔离/接管控状态）
// 主策略组、优选组、备用组均按当前 profile / groups.tsv 动态解析；
// 手动在面板选了其它非受管组/节点时不干预。

let fs = require("fs");

let MAIN_GROUP = "";
let DEFAULT_PREFERRED = "⚡测速优选-url-test";
let BANGUARD_PIN = "/var/run/prism-rs-banguard.pin";
let DEFAULT_BACKUP_CANDIDATES = ["🇺🇸美国节点", "🇭🇰香港节点", "♻️自动选择"];
let PROBE_GROUP_NAME = "🎯防BAN检测";
let CFG = "/etc/config/prism_rs";
let STATE = "/etc/prism-rs/speedtest/node-health.json";
let LEGACY_STATE = "/var/run/prism-rs/node-health.json";
let GROUPS_TSV = "/etc/prism-rs/speedtest/groups.tsv";
let PROFILE_PATH = "/etc/prism-rs/profiles/default.yaml";
let TMP_GROUPS = "/tmp/nh.groups";
let SEEN = "/var/run/prism-rs/node-health.seen";
let PROFILE_GROUPS = [];
let MANAGED_LIST = [];
let MANAGED_MAP = {};
let last_saved_sig = "";
let TMP_PX = "/tmp/nh.px";
let TMP_LOG = "/tmp/nh.log";
let TMP_DELAY = "/tmp/nh.delay";
let TMP_TSV = "/tmp/nh.tsv";
let TMP_PUT = "/tmp/nh.put";
let TMP_CODE = "/tmp/nh.code";
let POLL_MS = 2000;

let cfg = {
	ctrl: "9090",
	ban_action: "exclude",
	health_enabled: "1",
	fail_threshold: 3,
	error_window: 90,
	cooldown: 600,
	eval_interval: 10,
	probe_url: "http://google.com/generate_204",
	probe_timeout: 2000,
	error_penalty: 5000,
	loss_penalty: 50,
	primary_group: "",
	backup_groups: "",
	prefer_type: "url-test",
	active_profile: "/etc/prism-rs/profiles/default.yaml"
};

function sh(c) { system(c); return true; }
function now() { let t = time(); return t == null ? 0 : +t; }
function rd(p) {
	let s = null;
	try { s = fs.readfile(p); } catch (e) { return ""; }
	return s == null ? "" : "" + s;
}
function trimr(s) { return replace("" + s, /[\r\n]+$/, ""); }
function jesc(s) { return replace("" + s, /[\\"]/g, function(c) { return "\\" + c; }); }
function log(msg) {
	let m = replace("" + msg, /['\\]/g, "");
	sh(sprintf("logger -t prism-health '%s'", m));
}
function enc(s) {
	let out = "";
	for (let i = 0; i < length(s); i++) {
		let c = substr(s, i, 1), n = ord(c);
		if ((n >= 48 && n <= 57) || (n >= 65 && n <= 90) || (n >= 97 && n <= 122) ||
		    n == 45 || n == 46 || n == 95 || n == 126) out += c;
		else out += sprintf("%%%02X", n);
	}
	return out;
}
function iv(v, def, lo, hi) {
	if (v == null || v == "") return def;
	let n = +v;
	if (n != n) return def;
	n = n - (n % 1);
	if (n < lo) n = lo;
	if (n > hi) n = hi;
	return n;
}
function nval(v) {
	if (v == null || v == "") return -1;
	let n = +v;
	if (n != n) return -1;
	return n;
}

// ---------------- config ----------------
function load_cfg() {
	let raw = rd(CFG);
	let o = {
		ctrl: "9090",
		ban_action: "exclude",
		health_enabled: "1",
		fail_threshold: 3,
		error_window: 90,
		cooldown: 600,
		eval_interval: 10,
		probe_url: "http://google.com/generate_204",
		probe_timeout: 2000,
		error_penalty: 5000,
		loss_penalty: 50,
		primary_group: "",
		backup_groups: "",
		prefer_type: "url-test",
		active_profile: "/etc/prism-rs/profiles/default.yaml"
	};
	let sec = "";
	for (let ln in split(raw, "\n")) {
		ln = trim(ln);
		if (length(ln) == 0 || substr(ln, 0, 1) == "#") continue;
		if (substr(ln, 0, 7) == "config ") {
			let p = split(ln, " ");
			sec = p[1] == null ? "" : p[1];
			if (sec == "main") sec = "config";
			continue;
		}
		if (substr(ln, 0, 7) != "option ") continue;
		let q = split(ln, "'");
		if (length(q) < 2) continue;
		let k = trim(substr(q[0], 7));
		let v = q[1];
		if (sec == "config") {
			if (k == "ctrl_port") o.ctrl = v;
			else if (k == "mixed_port") o.mixed = v;
			else if (k == "active_profile") {
				if (match(v, /^\/etc\/prism-rs\/[A-Za-z0-9_.\/-]+$/)) o.active_profile = v;
			}
		} else if (sec == "speedtest") {
			if (k == "ban_action") o.ban_action = v;
			else if (k == "health_enabled") o.health_enabled = v;
			else if (k == "health_fail_threshold") o.fail_threshold = iv(v, 3, 2, 10);
			else if (k == "health_error_window") o.error_window = iv(v, 90, 10, 3600);
			else if (k == "health_cooldown") o.cooldown = iv(v, 600, 30, 86400);
			else if (k == "health_eval_interval") o.eval_interval = iv(v, 10, 5, 3600);
			else if (k == "health_probe_url") o.probe_url = v;
			else if (k == "health_probe_timeout") o.probe_timeout = iv(v, 2000, 1000, 15000);
			else if (k == "health_error_penalty") o.error_penalty = iv(v, 5000, 0, 60000);
			else if (k == "health_loss_penalty") o.loss_penalty = iv(v, 50, 0, 1000);
			else if (k == "health_primary_group") o.primary_group = v;
			else if (k == "health_backup_groups") o.backup_groups = v;
			else if (k == "speedtest_group_prefer") {
				if (v == "url-test" || v == "fallback" || v == "load-balance" || v == "select") o.prefer_type = v;
			}
		}
	}
	if (o.health_enabled != "0") o.health_enabled = "1";
	if (o.ban_action != "mark") o.ban_action = "exclude";
	return o;
}

// ---------------- state ----------------
function normalize_state(o) {
	if (o == null || type(o) != "object") o = {};
	if (o.nodes == null || type(o.nodes) != "object") o.nodes = {};
	if (o.managed_choice == null) o.managed_choice = "";
	if (o.pref_group == null) o.pref_group = "";
	if (o.backup_active == null) o.backup_active = 0;
	if (o.last_eval == null) o.last_eval = 0;
	if (o.reselect == null) o.reselect = 0;
	if (o.primary_pick == null) o.primary_pick = "";
	if (o.backup_pick == null) o.backup_pick = "";
	if (o.last_switch_ts == null) o.last_switch_ts = 0;
	if (o.probe_fails == null || type(o.probe_fails) != "object") o.probe_fails = {};
	if (o.pref_fail_rounds == null) o.pref_fail_rounds = 0;
	return o;
}
function parse_state_file(path) {
	let raw = rd(path);
	if (length(raw) == 0) return null;
	let o = null;
	try { o = json(raw); } catch (e) { o = null; }
	if (o == null || type(o) != "object") return null;
	return o;
}
function state_sig(s) {
	let a = [];
	push(a, sprintf("m=%s|pg=%s|b=%d|pp=%s|bp=%s|pf=%d|ls=%d|r=%d",
		s.managed_choice, s.pref_group, s.backup_active == 1 ? 1 : 0,
		s.primary_pick, s.backup_pick, s.pref_fail_rounds, s.last_switch_ts,
		s.reselect == 1 ? 1 : 0));
	for (let k in s.nodes) {
		let n = s.nodes[k];
		if (n == null) continue;
		push(a, sprintf("n:%s:%s:%s:%s:%s:%s", k,
			n.quarantine_until == null ? 0 : n.quarantine_until,
			n.strikes == null ? 0 : n.strikes,
			n.errors == null ? 0 : n.errors,
			n.total_errors == null ? 0 : n.total_errors,
			n.last_error_ts == null ? 0 : n.last_error_ts));
	}
	for (let k in s.probe_fails) {
		let v = +s.probe_fails[k];
		if (v != 0) push(a, sprintf("f:%s:%d", k, v));
	}
	let out = "";
	for (let i = 0; i < length(a); i++) out += a[i] + "\n";
	return out;
}
function save_state(s, force) {
	let sig = state_sig(s);
	if (!force && sig == last_saved_sig) return false;
	s.updated = now();
	sh("mkdir -p /etc/prism-rs/speedtest");
	let tmp = STATE + ".tmp";
	let ok = false;
	let wr = null, rn = null;
	try { wr = fs.writefile(tmp, sprintf("%J\n", s)); } catch (e) { wr = null; }
	if (wr != null) {
		try { rn = fs.rename(tmp, STATE); } catch (e) { rn = null; }
		if (rn == true) ok = true;
	}
	if (!ok) {
		ok = (system("cp -f " + tmp + " " + STATE + " 2>/dev/null && rm -f " + tmp + " 2>/dev/null") == 0);
	}
	if (!ok) return false;
	last_saved_sig = sig;
	return true;
}
function load_state() {
	let o = parse_state_file(STATE);
	let migrated = false;
	if (o == null) {
		o = parse_state_file(LEGACY_STATE);
		if (o != null) migrated = true;
	}
	o = normalize_state(o);
	if (o.pref_group == "" && o.managed_choice != "" && MANAGED_MAP[o.managed_choice] != null)
		o.pref_group = o.managed_choice;
	if (migrated) {
		o = normalize_state(o);
		if (save_state(o, true)) sh("rm -f " + LEGACY_STATE + " 2>/dev/null");
	}
	return o;
}

// ---------------- controller ----------------
function fetch_proxies() {
	sh(sprintf("curl -s --max-time 4 'http://127.0.0.1:%s/proxies' -o %s 2>/dev/null", cfg.ctrl, TMP_PX));
	let raw = rd(TMP_PX);
	if (length(raw) == 0) return null;
	let o = null;
	try { o = json(raw); } catch (e) { o = null; }
	if (o == null || o.proxies == null || type(o.proxies) != "object") return null;
	return o.proxies;
}
function is_group_type(t) {
	return t == "Selector" || t == "URLTest" || t == "Fallback" || t == "LoadBalance" || t == "Relay";
}
function resolve_leaf(name, px) {
	if (name == null) return "";
	let n = "" + name;
	let i = 0;
	while (px[n] != null && i < 10) {
		let p = px[n];
		if (p.type == null || !is_group_type("" + p.type)) break;
		if (p.now == null || "" + p.now == "") return "";
		n = "" + p.now;
		i++;
	}
	if (px[n] == null) return "";
	let t = px[n].type == null ? "" : "" + px[n].type;
	if (t == "Direct" || t == "Reject" || t == "Compatible" || t == "Pass" || t == "Selector" || t == "URLTest" || t == "Fallback" || t == "LoadBalance" || t == "Relay") return "";
	return n;
}
function put_proxy(group, name) {
	let wr = null; try { wr = fs.writefile(TMP_PUT, sprintf('{"name":"%s"}', jesc(name))); } catch (e) { wr = null; }
	if (wr == null) return "ERR";
	sh(sprintf("curl -s --max-time 5 -o /dev/null -w '%%{http_code}' -X PUT -H 'Content-Type: application/json' --data-binary @%s 'http://127.0.0.1:%s/proxies/%s' > %s 2>/dev/null",
		TMP_PUT, cfg.ctrl, enc(group), TMP_CODE));
	let code = trim(rd(TMP_CODE));
	if (length(code) == 0) code = "ERR";
	return code;
}
function put_ok(code) {
	return code == "200" || code == "204";
}

// ---------------- dynamic groups ----------------
function load_managed_groups() {
	let raw = rd(GROUPS_TSV);
	let list = [], map = {};
	for (let ln in split(raw, "\n")) {
		ln = trimr(ln);
		if (length(ln) == 0) continue;
		let a = split(ln, "\t");
		let g = a[0];
		if (length(g) == 0 || map[g] != null) continue;
		map[g] = { type: a[2] == null ? "" : "" + a[2] };
		push(list, g);
	}
	MANAGED_LIST = list;
	MANAGED_MAP = map;
	return map;
}
function refresh_profile_groups() {
	let prof = cfg.active_profile == null ? "" : "" + cfg.active_profile;
	if (!match(prof, /^\/etc\/prism-rs\/[A-Za-z0-9_.\/-]+$/)) prof = "/etc/prism-rs/profiles/default.yaml";
	PROFILE_PATH = prof;
	sh("rm -f " + TMP_GROUPS + " 2>/dev/null");
	let rc = system(sprintf("/usr/libexec/prism-rs/prism-rs-group profile-groups '%s' > %s 2>/dev/null", prof, TMP_GROUPS));
	let raw = rd(TMP_GROUPS);
	let arr = [], seen = {};
	if (rc == 0) {
		for (let ln in split(raw, "\n")) {
			let g = trim(trimr(ln));
			if (length(g) == 0 || seen[g] != null || g == PROBE_GROUP_NAME) continue;
			seen[g] = 1;
			push(arr, g);
		}
	}
	PROFILE_GROUPS = arr;
	MAIN_GROUP = length(arr) > 0 ? arr[0] : "";
	return arr;
}
function resolve_preferred_group(state, mainNow, px) {
	if (cfg.primary_group != "") return cfg.primary_group;
	if (mainNow != "" && MANAGED_MAP[mainNow] != null && px[mainNow] != null) return mainNow;
	let prefByType = "⚡测速优选-" + (cfg.prefer_type == null ? "url-test" : cfg.prefer_type);
	if (px[prefByType] != null) return prefByType;
	let saved = state.pref_group == null ? "" : "" + state.pref_group;
	if (saved != "" && px[saved] != null && (MANAGED_MAP[saved] != null || saved == DEFAULT_PREFERRED)) return saved;
	if (px[DEFAULT_PREFERRED] != null) return DEFAULT_PREFERRED;
	let sfx = "-" + (cfg.prefer_type == null ? "url-test" : cfg.prefer_type);
	for (let i = 0; i < length(MANAGED_LIST); i++) {
		let g = MANAGED_LIST[i];
		if (px[g] != null && length(g) >= length(sfx) && substr(g, length(g) - length(sfx)) == sfx) return g;
	}
	for (let i = 0; i < length(MANAGED_LIST); i++) {
		let g = MANAGED_LIST[i];
		if (px[g] != null) return g;
	}
	return prefByType;
}
function build_backup_groups(px, mainName, prefGroup) {
	let out = [], seen = {};
	seen[mainName] = 1;
	seen[prefGroup] = 1;
	seen[PROBE_GROUP_NAME] = 1;
	if (cfg.backup_groups != "") {
		let arr = split(cfg.backup_groups, ",");
		for (let i = 0; i < length(arr); i++) {
			let b = trim(arr[i]);
			if (length(b) == 0 || px[b] == null || seen[b] != null) continue;
			seen[b] = 1;
			push(out, b);
		}
		return out;
	}
	for (let i = 0; i < length(DEFAULT_BACKUP_CANDIDATES); i++) {
		let b = DEFAULT_BACKUP_CANDIDATES[i];
		if (px[b] == null || seen[b] != null) continue;
		seen[b] = 1;
		push(out, b);
	}
	if (length(out) > 0) return out;
	for (let i = 0; i < length(PROFILE_GROUPS); i++) {
		let g = PROFILE_GROUPS[i];
		if (seen[g] != null || MANAGED_MAP[g] != null) continue;
		let p = px[g];
		if (p == null) continue;
		let t = p.type == null ? "" : "" + p.type;
		if (t == "Selector" || t == "URLTest" || t == "Fallback" || t == "LoadBalance") {
			seen[g] = 1;
			push(out, g);
			if (length(out) >= 3) break;
		}
	}
	return out;
}

// ---------------- logs ----------------
function line_group(line) {
	let a = index(line, "dial ");
	if (a < 0) return "";
	let rest = substr(line, a + 5);
	let b = index(rest, " (match");
	if (b > 0) return trim(substr(rest, 0, b));
	let sp = split(rest, " ");
	return sp[0] == null ? "" : sp[0];
}
function is_fail_line(line) {
	if (index(line, "mihomo[") < 0) return false;
	if (index(line, "[WARNING]") < 0 && index(line, "[ERROR]") < 0) return false;
	if (index(line, "dial ") < 0 || index(line, "error:") < 0) return false;
	let keys = [
		"unexpected status: 502", "unexpected status: 503", "unexpected status: 504",
		"unexpected eof", "TLS handshake", "connection reset",
		"i/o timeout", "context deadline exceeded", "no route to host",
		"network is unreachable", "broken pipe", "timeout"
	];
	for (let k in keys) {
		if (index(line, k) >= 0) return true;
	}
	return false;
}
function fail_weight(line) {
	if (index(line, "unexpected status: 503") >= 0 || index(line, "unexpected status: 504") >= 0 || index(line, "unexpected status: 502") >= 0) return 2;
	return 1;
}
function record_failure(state, leaf, nowt, line) {
	let n = state.nodes[leaf];
	if (n == null || type(n) != "object") n = {};
	if (n.quarantine_until == null) n.quarantine_until = 0;
	if (n.strikes == null) n.strikes = 0;
	if (n.last_error_ts == null) n.last_error_ts = 0;
	if (n.errors == null) n.errors = 0;
	if (n.total_errors == null) n.total_errors = 0;
	if (n.last_error_ts > 0 && nowt - n.last_error_ts > 21600) n.strikes = 0;
	if (nowt - n.last_error_ts > cfg.error_window) n.errors = 0;
	let w = fail_weight(line);
	n.errors = (n.errors == null ? 0 : n.errors) + w;
	n.total_errors = (n.total_errors == null ? 0 : n.total_errors) + 1;
	n.last_error_ts = nowt;
	let a = index(line, "--> ");
	if (a >= 0) {
		let rest = substr(line, a + 4);
		let b = index(rest, " error:");
		n.last_target = b > 0 ? substr(rest, 0, b) : substr(rest, 0, 80);
	}
	state.nodes[leaf] = n;
	if (n.errors >= cfg.fail_threshold && n.quarantine_until <= nowt) {
		n.strikes = (n.strikes == null ? 0 : n.strikes) + 1;
		let cd = cfg.cooldown;
		let i = 1;
		while (i < n.strikes && cd < cfg.cooldown * 24) {
			cd = cd * 2;
			i++;
		}
		if (cd > cfg.cooldown * 24) cd = cfg.cooldown * 24;
		n.quarantine_until = nowt + cd;
		state.nodes[leaf] = n;
		state.reselect = 1;
		log(sprintf("quarantine node=%s errors=%d strike=%d cooldown=%ds last=%s", leaf, n.errors, n.strikes, cd, n.last_target == null ? "" : n.last_target));
	}
	return n;
}
function process_logs(state) {
	sh(sprintf("logread -e mihomo 2>/dev/null | tail -n 200 > %s", TMP_LOG));
	let raw = rd(TMP_LOG);
	let lines = [];
	for (let ln in split(raw, "\n")) {
		ln = trimr(ln);
		if (length(ln) > 0) push(lines, ln);
	}
	let seen_raw = null;
	let have_seen = false;
	try { seen_raw = fs.readfile(SEEN); } catch (e) { seen_raw = null; }
	if (seen_raw != null && length("" + seen_raw) > 0) have_seen = true;
	if (!have_seen) {
		try { fs.writefile(SEEN, length(raw) > 0 ? raw : "\n"); } catch (e) {}
		return 0;
	}
	// 读已见行
	let smap = {};
	for (let ln in split(seen_raw == null ? "" : "" + seen_raw, "\n")) {
		ln = trimr(ln);
		if (length(ln) > 0) smap[ln] = 1;
	}
	let fresh = [];
	for (let ln in lines) {
		if (smap[ln] == null) {
			smap[ln] = 1;
			push(fresh, ln);
		}
	}
	let fresh_fail = [];
	for (let ln in fresh) {
		if (is_fail_line(ln)) push(fresh_fail, ln);
	}
	let px = null;
	if (length(fresh_fail) > 0) {
		px = fetch_proxies();
		// 抓取当前代理状态失败时不更新 seen，下一轮继续处理这些错误行，避免漏记
		if (px == null) return 0;
	}
	// 更新 seen 文件为当前最后 200 行（仅在确有新行或为空时写，避免无意义写盘）
	if (length(fresh) > 0 || length(seen_raw) == 0) {
		let start = length(lines) - 200;
		if (start < 0) start = 0;
		let out = "";
		for (let i = start; i < length(lines); i++) out += lines[i] + "\n";
		try { fs.writefile(SEEN, out); } catch (e) {}
	}
	if (length(fresh_fail) == 0) return 0;
	let failed = 0;
	for (let ln in fresh_fail) {
		let grp = line_group(ln);
		let leaf = "";
		if (length(grp) > 0 && px[grp] != null) leaf = resolve_leaf(grp, px);
		if (leaf == "") leaf = resolve_leaf(MAIN_GROUP, px);
		if (leaf == "") continue;
		let nowt = now();
		record_failure(state, leaf, nowt, ln);
		failed++;
	}
	return failed;
}

// 全局当前 state 引用，供候选评分读取错误/隔离
let state_cur = null;
let probe_seq = 0;

// ---------------- scoring & fast probing ----------------
function load_tsv() {
	sh(sprintf("cat /etc/prism-rs/speedtest/*.tsv > %s 2>/dev/null", TMP_TSV));
	let raw = rd(TMP_TSV);
	let map = {};
	for (let ln in split(raw, "\n")) {
		ln = trimr(ln);
		if (length(ln) == 0) continue;
		let a = split(ln, "\t");
		if (length(a) < 2) continue;
		let nm = a[0];
		if (length(nm) == 0) continue;
		let rec = {
			lat: nval(a[1]),
			dl: nval(a[2]),
			ul: nval(a[3]),
			loss: nval(a[4]),
			jitter: nval(a[5]),
			ban: nval(a[6]) == 1 ? 1 : 0,
			note: a[7] == null ? "" : "" + a[7]
		};
		let old = map[nm];
		if (old == null || (+rec.dl) > (+old.dl)) map[nm] = rec;
	}
	return map;
}

function node_history_delay(p) {
	if (p == null || p.history == null || type(p.history) != "array" || length(p.history) == 0) return 0;
	let h = p.history[length(p.history) - 1];
	if (h == null || h.delay == null) return 0;
	let d = +h.delay;
	return d > 0 ? d : 0;
}

function node_eligible(nm, px, nowt, tsv, banExclude) {
	let p = px[nm];
	if (p == null) return false;
	let pt = p.type == null ? "" : "" + p.type;
	if (is_group_type(pt)) return false;
	if (match(nm, /剩余|到期|官网|套餐|重置|流量|订阅/)) return false;
	let ts = tsv[nm];
	if (ts != null) {
		if (index(ts.note, "高丢包") >= 0 || index(ts.note, "低速跳过") >= 0) return false;
		if (ts.ban == 1 && banExclude) return false;
	}
	let nd = state_cur.nodes[nm];
	if (nd != null && nd.quarantine_until != null && nd.quarantine_until > nowt) return false;
	return true;
}

function base_node_score(nm, px, tsv, nowt) {
	let ts = tsv[nm];
	let score = 0;
	let detail = "";
	if (ts != null && ts.lat >= 0) {
		score += ts.lat;
		detail += sprintf(" lat=%d", ts.lat);
	} else {
		let hd = node_history_delay(px[nm]);
		if (hd > 0) {
			score += hd;
			detail += sprintf(" hist=%d", hd);
		} else {
			score += 5000;
		}
	}
	if (ts != null) {
		if (ts.loss >= 0) { score += ts.loss * cfg.loss_penalty; detail += sprintf(" loss=%d%%", ts.loss); }
		if (ts.jitter > 0) { score += ts.jitter / 2; detail += sprintf(" jit=%dms", ts.jitter); }
	}
	let nd = state_cur.nodes[nm];
	let errs = 0;
	if (nd != null && nd.last_error_ts != null && (nowt - nd.last_error_ts) <= cfg.error_window) errs = nd.errors == null ? 0 : +nd.errors;
	if (errs > 0) {
		score += errs * cfg.error_penalty;
		detail += sprintf(" err=%d", errs);
	}
	return { name: nm, score: score, detail: trim(detail) };
}

function pick_top_candidates(group, px, nowt, tsv, limit, cur) {
	let g = px[group];
	if (g == null || g.all == null) return [];
	let banExclude = cfg.ban_action != "mark";
	let arr = [];
	for (let i = 0; i < length(g.all); i++) {
		let nm = g.all[i];
		if (nm == null) continue;
		nm = "" + nm;
		if (!node_eligible(nm, px, nowt, tsv, banExclude)) continue;
		push(arr, base_node_score(nm, px, tsv, nowt));
	}
	let out = [];
	while (length(out) < limit && length(arr) > 0) {
		let bi = 0;
		for (let i = 1; i < length(arr); i++) {
			if (arr[i].score < arr[bi].score) bi = i;
		}
		push(out, arr[bi].name);
		let na = [];
		for (let i = 0; i < length(arr); i++) {
			if (i != bi) push(na, arr[i]);
		}
		arr = na;
	}
	if (cur != null && cur != "") {
		let has = false;
		for (let i = 0; i < length(out); i++) if (out[i] == cur) has = true;
		if (!has && px[cur] != null && !is_group_type(px[cur].type == null ? "" : "" + px[cur].type) && node_eligible(cur, px, nowt, tsv, banExclude)) {
			let no = [cur];
			for (let i = 0; i < length(out); i++) push(no, out[i]);
			out = no;
		}
	}
	return out;
}

function probe_nodes(nodes) {
	let res = {};
	let n = length(nodes);
	if (n == 0) return res;
	probe_seq = probe_seq + 1;
	let base = sprintf("/tmp/nh.probe.%d.%d", now(), probe_seq);
	let secs = 2 + ((cfg.probe_timeout - (cfg.probe_timeout % 1000)) / 1000);
	let cmd = "";
	for (let i = 0; i < n; i++) {
		let nm = nodes[i];
		res[nm] = 0;
		cmd += sprintf("curl -s --max-time %d 'http://127.0.0.1:%s/proxies/%s/delay?url=%s&timeout=%d' -o %s.%d 2>/dev/null & ",
			secs, cfg.ctrl, enc(nm), enc(cfg.probe_url), cfg.probe_timeout, base, i);
	}
	sh(cmd + "wait");
	for (let i = 0; i < n; i++) {
		let nm = nodes[i];
		let raw = rd(sprintf("%s.%d", base, i));
		if (length(raw) > 0) {
			let o = null;
			try { o = json(raw); } catch (e) { o = null; }
			if (o != null && type(o) == "object" && o.delay != null) {
				let d = +o.delay;
				if (d > 0) res[nm] = d;
			}
		}
	}
	sh(sprintf("rm -f %s.*", base));
	return res;
}

function pick_best_probed(nodes, delays, px, tsv, nowt) {
	let best = null;
	let banExclude = cfg.ban_action != "mark";
	for (let i = 0; i < length(nodes); i++) {
		let nm = nodes[i];
		let dl = delays[nm];
		if (dl == null || !(+dl > 0)) continue;
		if (!node_eligible(nm, px, nowt, tsv, banExclude)) continue;
		let ts = tsv[nm];
		let nd = state_cur.nodes[nm];
		let errs = 0;
		if (nd != null && nd.last_error_ts != null && (nowt - nd.last_error_ts) <= cfg.error_window) errs = nd.errors == null ? 0 : +nd.errors;
		let score = +dl + errs * cfg.error_penalty;
		let detail = sprintf("lat=%dms", +dl);
		if (ts != null) {
			if (ts.loss >= 0) { score += ts.loss * cfg.loss_penalty; detail += sprintf(" loss=%d%%", ts.loss); }
			if (ts.jitter > 0) { score += ts.jitter / 2; detail += sprintf(" jit=%dms", ts.jitter); }
		}
		if (errs > 0) detail += sprintf(" recent_err=%d", errs);
		let rec = { name: nm, score: score, delay: +dl, errs: errs, detail: detail };
		if (best == null || rec.score < best.score || (rec.score == best.score && rec.errs < best.errs)) best = rec;
	}
	return best;
}

function probe_group_top(group, px, nowt, tsv, limit, cur) {
	let g = px[group];
	if (g == null) return { nodes: [], delays: {}, pick: null };
	let nodes = pick_top_candidates(group, px, nowt, tsv, limit, cur);
	let delays = probe_nodes(nodes);
	let pick = pick_best_probed(nodes, delays, px, tsv, nowt);
	return { nodes: nodes, delays: delays, pick: pick };
}

function read_banguard_pin() {
	let raw = "";
	try { raw = fs.readfile(BANGUARD_PIN); } catch (e) { return null; }
	if (raw == null || length("" + raw) == 0) return null;
	let r = { group: "", node: "", type: "" };
	for (let ln in split("" + raw, "\n")) {
		ln = trimr(ln);
		if (substr(ln, 0, 6) == "group=") r.group = substr(ln, 6);
		else if (substr(ln, 0, 5) == "node=") r.node = substr(ln, 5);
		else if (substr(ln, 0, 5) == "type=") r.type = substr(ln, 5);
	}
	if (r.group == "" || r.node == "") return null;
	return r;
}

function evaluate(nowt, px, state) {
	state_cur = state;
	load_managed_groups();
	if (MAIN_GROUP == "" || px[MAIN_GROUP] == null) refresh_profile_groups();
	let main = px[MAIN_GROUP];
	if (main == null) {
		log("main-group-missing " + (MAIN_GROUP == "" ? "-" : MAIN_GROUP));
		return false;
	}
	let mainNow = main.now == null ? "" : "" + main.now;
	let prefGroup = resolve_preferred_group(state, mainNow, px);

	// 只接管优选组（含 groups.tsv 注册的 select/url-test/fallback/load-balance 组），
	// 或本脚本上次接管/切到的组；其余视为用户手动选择，不干预。
	let managed = false;
	if (mainNow == prefGroup) managed = true;
	if (state.managed_choice != "" && mainNow == state.managed_choice) managed = true;
	if (!managed) {
		if (state.backup_active != 0) state.backup_active = 0;
		if (state.managed_choice != "" && mainNow != state.managed_choice) {
			state.managed_choice = "";
			state.pref_group = "";
			state.primary_pick = "";
			state.backup_pick = "";
			state.pref_fail_rounds = 0;
		}
		return false;
	}
	if (mainNow == prefGroup) {
		state.managed_choice = prefGroup;
		state.pref_group = prefGroup;
	}
	let backup = build_backup_groups(px, MAIN_GROUP, prefGroup);
	let tsv = load_tsv();

	// 防 BAN 守护已用 fixed 锁定安全节点时，健康守护尊重该节点，不抢组
	let bpin = read_banguard_pin();
	if (bpin != null && bpin.group == prefGroup) {
		let gPin = px[prefGroup];
		let pinInGroup = false;
		if (gPin != null && gPin.all != null) {
			for (let i = 0; i < length(gPin.all); i++) if (gPin.all[i] == bpin.node) { pinInGroup = true; break; }
		}
		let pnode = px[bpin.node];
		let ndPin = state.nodes[bpin.node];
		let pinQuar = ndPin != null && ndPin.quarantine_until != null && ndPin.quarantine_until > nowt;
		if (pinInGroup && pnode != null && pnode.alive != false && !pinQuar) {
			let changedPin = false;
			if (mainNow != prefGroup) {
				let code = put_proxy(MAIN_GROUP, prefGroup);
				if (!put_ok(code)) {
					log(sprintf("backup-recover-pin-failed %s -> %s http=%s", mainNow, prefGroup, code));
					return false;
				}
				log(sprintf("backup-recover-pin %s -> %s http=%s", mainNow, prefGroup, code));
				state.managed_choice = prefGroup;
				state.pref_group = prefGroup;
				state.backup_active = 0;
				state.last_switch_ts = nowt;
				changedPin = true;
				px = fetch_proxies();
				if (px == null) return changedPin;
				state_cur = state;
			}
			let g2 = px[prefGroup];
			let cur2 = g2 != null && g2.now != null ? "" + g2.now : "";
			let fixed2 = g2 != null && g2.fixed != null ? "" + g2.fixed : "";
			if (cur2 != bpin.node || (fixed2 != "" && fixed2 != bpin.node)) {
				let code2 = put_proxy(prefGroup, bpin.node);
				if (!put_ok(code2)) {
					log(sprintf("select-pin-failed primary=%s from=%s http=%s", bpin.node, cur2, code2));
					state.backup_active = 0;
					return changedPin;
				}
				log(sprintf("select primary=%s from=%s fixed=%s http=%s (banguard-pin)", bpin.node, cur2, fixed2 == "" ? "-" : fixed2, code2));
				state.primary_pick = bpin.node;
				state.last_switch_ts = nowt;
				changedPin = true;
			}
			state.backup_active = 0;
			return changedPin;
		}
	}

	let g = px[prefGroup];
	if (g == null) return false;
	let cur = g.now != null ? "" + g.now : "";
	let curFixed = g.fixed != null ? "" + g.fixed : "";

	// 备用组期间：只快速探测优选组前 3 个候选，成功即切回，不再等一整轮 60 秒。
	if (mainNow != prefGroup) {
		let pr = probe_group_top(prefGroup, px, nowt, tsv, 3, cur);
		if (pr.pick != null) {
			let code = put_proxy(MAIN_GROUP, prefGroup);
			if (!put_ok(code)) {
				log(sprintf("backup-recover-failed %s -> %s http=%s", mainNow, prefGroup, code));
				return false;
			}
			let code2 = put_proxy(prefGroup, pr.pick.name);
			log(sprintf("backup-recover %s -> %s http=%s pick=%s http2=%s (%s)", mainNow, prefGroup, code, pr.pick.name, code2, pr.pick.detail));
			state.managed_choice = prefGroup;
			state.pref_group = prefGroup;
			state.backup_active = 0;
			if (put_ok(code2)) state.primary_pick = pr.pick.name;
			state.pref_fail_rounds = 0;
			if (cur != "") state.probe_fails[cur] = 0;
			state.last_switch_ts = nowt;
			return true;
		}
		return false;
	}

	// 正常状态：只探测当前节点 + 按测速/历史评分选出的前 3 个候选。
	let pr = probe_group_top(prefGroup, px, nowt, tsv, 3, cur);
	let delays = pr.delays;
	let pick = pr.pick;
	let curNd = state.nodes[cur];
	let curQuar = curNd != null && curNd.quarantine_until != null && curNd.quarantine_until > nowt;
	let curDelay = (cur != "" && delays[cur] != null) ? +delays[cur] : 0;
	let pfails = 2;
	if (cur != "") {
		if (curDelay > 0 && !curQuar) pfails = 0;
		else {
			let prev = state.probe_fails[cur] == null ? 0 : +state.probe_fails[cur];
			pfails = curQuar ? 2 : prev + 1;
		}
		let oldv = state.probe_fails[cur] == null ? -1 : +state.probe_fails[cur];
		if (oldv != pfails) state.probe_fails[cur] = pfails;
	}

	if (cur != "" && curDelay > 0 && !curQuar) {
		state.pref_fail_rounds = 0;
		let should = false;
		if (pick != null && pick.name != cur && curDelay >= 800 && pick.score < curDelay * 0.5) should = true;
		let target = (should && pick != null) ? pick.name : cur;
		let changed = false;
		if (target != cur || (curFixed != "" && curFixed != target)) {
			let code = put_proxy(prefGroup, target);
			if (!put_ok(code)) {
				log(sprintf("select-failed primary=%s from=%s http=%s", target, cur, code));
				return false;
			}
			if (target != cur) {
				log(sprintf("select primary=%s from=%s fixed=%s score=%d http=%s (%s)", target, cur, curFixed == "" ? "-" : curFixed,
					pick != null ? pick.score : curDelay, code, pick != null ? pick.detail : sprintf("lat=%dms", curDelay)));
			} else {
				log(sprintf("relock primary=%s fixed=%s http=%s", target, curFixed == "" ? "-" : curFixed, code));
			}
			state.primary_pick = target;
			state.last_switch_ts = nowt;
			changed = true;
		}
		state.backup_active = 0;
		return changed;
	}

	// 当前节点单次探测失败：先保留一次，避免瞬时抖动误切。
	if (pfails < 2) {
		state.pref_fail_rounds = 0;
		log(sprintf("probe-fail hold primary=%s fail=%d/2", cur == "" ? "-" : cur, pfails));
		return false;
	}

	// 当前节点连续 2 次失败（或已隔离）：切到本轮探测成功的最高分候选。
	if (pick != null && pick.name != cur) {
		let code = put_proxy(prefGroup, pick.name);
		if (!put_ok(code)) {
			log(sprintf("select-failed primary=%s from=%s http=%s (fail=%d)", pick.name, cur == "" ? "-" : cur, code, pfails));
			return false;
		}
		log(sprintf("select primary=%s from=%s fixed=%s score=%d http=%s (%s) fail=%d",
			pick.name, cur == "" ? "-" : cur, curFixed == "" ? "-" : curFixed, pick.score, code, pick.detail, pfails));
		state.primary_pick = pick.name;
		if (cur != "") state.probe_fails[cur] = 0;
		state.pref_fail_rounds = 0;
		state.backup_active = 0;
		state.last_switch_ts = nowt;
		return true;
	}

	// 本轮候选也没有成功的：连续 2 轮都无可用候选才 fallback，避免单轮探测抖动。
	let pfr = (state.pref_fail_rounds == null ? 0 : +state.pref_fail_rounds) + 1;
	state.pref_fail_rounds = pfr;
	if (pfr < 2) {
		log(sprintf("probe-fail hold group=%s candidates=0 round=%d/2", prefGroup, pfr));
		return false;
	}

	for (let i = 0; i < length(backup); i++) {
		let bg = backup[i];
		let gBG = px[bg];
		if (gBG == null) continue;
		let bgCur = gBG.now != null ? "" + gBG.now : "";
		let bgFixed = gBG.fixed != null ? "" + gBG.fixed : "";
		let bgPick = null;
		// 若防 BAN 守护把 fixed 固定在备用组上，同样尊重它，避免互相覆盖
		if (bpin != null && bpin.group == bg) {
			let pinInBG = false;
			if (gBG.all != null) {
				for (let j = 0; j < length(gBG.all); j++) if (gBG.all[j] == bpin.node) { pinInBG = true; break; }
			}
			let pBG = px[bpin.node];
			let ndBG = state.nodes[bpin.node];
			let pinBGQuar = ndBG != null && ndBG.quarantine_until != null && ndBG.quarantine_until > nowt;
			if (pinInBG && pBG != null && pBG.alive != false && !pinBGQuar)
				bgPick = { name: bpin.node, score: 0, detail: "banguard-pin", delays: null };
		}
		if (bgPick == null) {
			let pr2 = probe_group_top(bg, px, nowt, tsv, 3, bgCur);
			bgPick = pr2.pick;
		}
		if (bgPick == null) continue;
		if (mainNow != bg || bgCur != bgPick.name || (bgFixed != "" && bgFixed != bgPick.name)) {
			let codeF = put_proxy(bg, bgPick.name);
			if (!put_ok(codeF)) {
				log(sprintf("fallback-fix-failed %s=%s from=%s http=%s", bg, bgPick.name, bgCur, codeF));
				continue;
			}
			log(sprintf("fallback-fix %s=%s from=%s fixed=%s http=%s (%s)", bg, bgPick.name, bgCur, bgFixed == "" ? "-" : bgFixed, codeF, bgPick.detail));
		}
		if (mainNow != bg) {
			let code = put_proxy(MAIN_GROUP, bg);
			if (!put_ok(code)) {
				log(sprintf("fallback-failed %s -> %s http=%s", mainNow, bg, code));
				continue;
			}
			log(sprintf("fallback %s -> %s http=%s pick=%s (%s)", mainNow, bg, code, bgPick.name, bgPick.detail));
			state.managed_choice = bg;
			state.pref_group = prefGroup;
			state.backup_pick = bgPick.name;
			state.last_switch_ts = nowt;
		}
		state.backup_active = 1;
		state.pref_fail_rounds = 0;
		return true;
	}
	return false;
}

// ---------------- main ----------------
sh("mkdir -p /etc/prism-rs/speedtest");
cfg = load_cfg();
load_managed_groups();
refresh_profile_groups();
if (MAIN_GROUP == "") log("warning: cannot resolve main group from profile");
let state = load_state();
let last_cfg = 0;
let last_save = 0;
let last_summary = 0;

while (true) {
	let nowt = now();
	if (nowt - last_cfg >= 30 || last_cfg == 0) {
		cfg = load_cfg();
		load_managed_groups();
		refresh_profile_groups();
		last_cfg = nowt;
	}
	if (cfg.health_enabled != "1") { sleep(5000); continue; }

	let failed = process_logs(state);
	let need = state.reselect == 1 || (nowt - (state.last_eval == null ? 0 : state.last_eval) >= cfg.eval_interval) || state.last_eval == 0;
	if (need) {
		let px = fetch_proxies();
		if (px != null) {
			let changed = evaluate(nowt, px, state);
			state.last_eval = nowt;
			state.reselect = 0;
			if (changed) failed++;
		}
	}
	// 仅在显著状态变化时落盘（节点隔离/错误计数/接管切换等），避免每 15s 无脑写 flash。
	if (nowt - last_save >= 2) {
		if (save_state(state, false)) last_save = nowt;
	}
	if (nowt - last_summary >= 300) {
		let n = 0;
		for (let k in state.nodes) if (state.nodes[k].quarantine_until != null && state.nodes[k].quarantine_until > nowt) n++;
		log(sprintf("summary managed=%s pref=%s backup=%s quarantined=%d", state.managed_choice == "" ? "-" : state.managed_choice,
			state.pref_group == "" ? "-" : state.pref_group, state.backup_active == 1 ? "1" : "0", n));
		last_summary = nowt;
	}
	sleep(POLL_MS);
}
