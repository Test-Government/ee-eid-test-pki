// The PKI's metrics, counted and served by nginx itself (the njs module of the base image):
// no further process and no further package. docker/entrypoint.sh wires it into the rendered
// configuration; docs/docker.md, "Metrics", lists what is served.
//
//   observe  runs in the log phase of every request on the three listeners (a js_set variable
//            that each access log format names) and adds to counters in a shared memory zone;
//   render   answers GET /metrics on the metrics listener in the Prometheus text format: those
//            counters, and what it reads at that moment from /proc and from the PKI's directories.
//
// Nothing here can hold a request up: observe touches memory only, and what fails is dropped.
import fs from 'fs';

// Upper bounds in seconds, the same in every Test-Government mock. nginx measures in
// milliseconds, so anything faster than that lands in the first bucket.
const BUCKETS = [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30, 60];
const LISTENERS = { '8080': 'http', '8081': 'ocsp', '8082': 'management' };
const METHODS = { GET: 1, HEAD: 1, POST: 1, PUT: 1, DELETE: 1, PATCH: 1, OPTIONS: 1 };
// Kernel clock ticks per second as /proc reports them (USER_HZ): 100 on every Linux platform
// the image is built for.
const TICKS = 100;

// The management API's routes (management/api/dispatch.sh), most specific first.
const MANAGEMENT = [
    [/^\/cas\/[^/]+\/leaves\/[^/]+\/[^/]+\/status$/, '/cas/{ca}/leaves/{code}/{type}/status'],
    [/^\/cas\/[^/]+\/leaves\/[^/]+\/[^/]+\.crt$/, '/cas/{ca}/leaves/{code}/{type}.crt'],
    [/^\/cas\/[^/]+\/leaves\/[^/]+\/[^/]+\.p12$/, '/cas/{ca}/leaves/{code}/{type}.p12'],
    [/^\/cas\/[^/]+\/leaves$/, '/cas/{ca}/leaves'],
    [/^\/cas\/[^/]+\/revocations$/, '/cas/{ca}/revocations'],
    [/^\/cas\/[^/]+\/ocsp$/, '/cas/{ca}/ocsp'],
    [/^\/cas\/[^/]+\/crl$/, '/cas/{ca}/crl'],
    [/^\/docs(\/.*)?$/, '/docs/{file}'],
];
const MANAGEMENT_PLAIN = { '/': 1, '/health': 1, '/cas': 1, '/ocsp': 1, '/crl': 1, '/leaves': 1, '/openapi.yaml': 1 };

// The request's path as a template, so that the label has a fixed set of values whatever is
// asked for. An OCSP request keeps its CA (the responders are one process each, and the
// question is which of them is slow); a GET with the request in the path folds into it.
function template(listener, r) {
    let uri = r.uri;
    if (listener === 'ocsp') {
        const ca = r.variables.pki_ocsp_ca;
        return ca ? '/' + ca : 'NOT_FOUND';
    }
    if (listener === 'http') {
        if (uri === '/') {
            return '/';
        }
        if (/^\/certs\/[^/]+\.crt$/.test(uri)) {
            return '/certs/{ca}.crt';
        }
        if (/^\/crl\/[^/]+\.crl$/.test(uri)) {
            return '/crl/{ca}.crl';
        }
        if (/^\/trust\//.test(uri)) {
            return '/trust/{file}';
        }
        return 'NOT_FOUND';
    }
    if (uri.length > 1 && uri.endsWith('/') && !uri.startsWith('/docs/')) {
        uri = uri.slice(0, -1);
    }
    if (MANAGEMENT_PLAIN[uri]) {
        return uri;
    }
    for (let i = 0; i < MANAGEMENT.length; i++) {
        if (MANAGEMENT[i][0].test(uri)) {
            return MANAGEMENT[i][1];
        }
    }
    return 'NOT_FOUND';
}

function bucket(seconds) {
    for (let i = 0; i < BUCKETS.length; i++) {
        if (seconds <= BUCKETS[i]) {
            return i;
        }
    }
    return BUCKETS.length;
}

function add(dict, series, seconds) {
    dict.incr(series + '|' + bucket(seconds), 1, 0);
    dict.incr(series + '|sum', seconds, 0);
}

// nginx writes one time per upstream attempt, separated by commas or colons, and "-" for none.
function upstreamSeconds(text) {
    if (!text) {
        return -1;
    }
    let total = 0, seen = false;
    const parts = text.split(/[,:]/);
    for (let i = 0; i < parts.length; i++) {
        const value = Number(parts[i].trim());
        if (parts[i].trim() !== '' && !isNaN(value)) {
            total += value;
            seen = true;
        }
    }
    return seen ? total : -1;
}

// The value of $pki_observe: always empty, evaluated once per request when the access log is
// written. By then the status and both times are final.
function observe(r) {
    try {
        const listener = LISTENERS[r.variables.server_port];
        if (!listener) {
            return '';
        }
        const dict = ngx.shared.pki_metrics;
        const method = METHODS[r.method] ? r.method : 'OTHER';
        const seconds = Number(r.variables.request_time) || 0;
        add(dict, 'r|' + listener + '|' + method + '|' + template(listener, r) + '|' + r.status, seconds);
        if (listener === 'ocsp' && r.variables.pki_ocsp_ca) {
            const upstream = upstreamSeconds(r.variables.upstream_response_time);
            if (upstream >= 0) {
                add(dict, 'o|' + r.variables.pki_ocsp_ca, upstream);
            }
        }
    } catch (e) {
        // A full zone or a request nginx could not parse: the request is served, not counted.
    }
    return '';
}

function label(value) {
    return '"' + String(value).replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\n/g, '\\n') + '"';
}

function number(value) {
    return String(Math.round(value * 1e6) / 1e6);
}

// A bucket's bound as the other mocks' client library writes it ("1.0", not "1"): the label is
// compared as text when series of several mocks are added up by le.
function bound(value) {
    const text = String(value);
    return text.indexOf('.') < 0 ? text + '.0' : text;
}

function histogram(out, name, help, series) {
    out.push('# HELP ' + name + ' ' + help);
    out.push('# TYPE ' + name + ' histogram');
    const keys = Object.keys(series).sort();
    for (let k = 0; k < keys.length; k++) {
        const one = series[keys[k]];
        const labels = one.labels;
        let count = 0;
        for (let i = 0; i < BUCKETS.length; i++) {
            count += one.buckets[i] || 0;
            out.push(name + '_bucket{' + labels + ',le=' + label(bound(BUCKETS[i])) + '} ' + count);
        }
        count += one.buckets[BUCKETS.length] || 0;
        out.push(name + '_bucket{' + labels + ',le="+Inf"} ' + count);
        out.push(name + '_sum{' + labels + '} ' + number(one.sum));
        out.push(name + '_count{' + labels + '} ' + count);
    }
}

function read(path) {
    try {
        return fs.readFileSync(path, 'utf8');
    } catch (e) {
        return '';
    }
}

function list(path) {
    try {
        return fs.readdirSync(path);
    } catch (e) {
        return [];
    }
}

// The responders the entry point started: <ca>.port names each one's port, <ca>.starts how
// often it was started.
function responders(runDir) {
    const found = {};
    const files = list(runDir + '/ocspd');
    for (let i = 0; i < files.length; i++) {
        if (files[i].endsWith('.port')) {
            const ca = files[i].slice(0, -5);
            found[ca] = {
                port: read(runDir + '/ocspd/' + files[i]).trim(),
                starts: Number(read(runDir + '/ocspd/' + ca + '.starts').trim()) || 0,
                up: 0,
            };
        }
    }
    return found;
}

// Every process of the container, as /proc shows it: what kind it is, the CPU time it has
// used and the memory it holds.
function processes(caOfPort) {
    const found = {};
    const pids = list('/proc');
    for (let i = 0; i < pids.length; i++) {
        const pid = pids[i];
        if (!/^[0-9]+$/.test(pid)) {
            continue;
        }
        const stat = read('/proc/' + pid + '/stat');
        const close = stat.lastIndexOf(')');
        if (close < 0) {
            continue;
        }
        const comm = stat.slice(stat.indexOf('(') + 1, close);
        const fields = stat.slice(close + 2).split(' ');
        const rss = /VmRSS:\s+([0-9]+) kB/.exec(read('/proc/' + pid + '/status'));
        const one = {
            pid: pid,
            parent: fields[1],
            self: (Number(fields[11]) + Number(fields[12])) / TICKS,
            start: fields[19],
            memory: rss ? Number(rss[1]) * 1024 : 0,
            kind: 'entrypoint',
        };
        if (comm === 'nginx') {
            one.kind = 'nginx';
        } else if (comm === 'fcgiwrap') {
            one.kind = 'fcgiwrap';
        } else if (comm === 'openssl') {
            const args = read('/proc/' + pid + '/cmdline').split('\0');
            const at = args.indexOf('-port');
            if (args[1] === 'ocsp' && at > 0 && caOfPort[args[at + 1]]) {
                one.kind = 'ocsp-responder:' + caOfPort[args[at + 1]];
            }
        }
        found[pid] = one;
    }
    // What the management API starts (the CGI script and the openssl it runs) lives for one
    // request: it is under fcgiwrap for memory and left out of the CPU time by kind, where a
    // scrape would catch it by chance. Its CPU time is in the container's total.
    const pidsFound = Object.keys(found);
    for (let i = 0; i < pidsFound.length; i++) {
        let up = found[pidsFound[i]], hops = 0;
        while (up && up.kind !== 'fcgiwrap' && hops++ < 16) {
            up = found[up.parent];
        }
        if (up && up.kind === 'fcgiwrap' && up !== found[pidsFound[i]]) {
            found[pidsFound[i]].kind = 'fcgiwrap';
            found[pidsFound[i]].descendant = true;
        }
    }
    return found;
}

// CPU seconds per kind of process, as counters that never go back: a responder is restarted
// whenever its CA issues or revokes, and what the old process had used is kept in the zone
// ("d|<kind>") when it is found gone.
function cpu(dict, items, found) {
    const live = {}, total = {};
    const pids = Object.keys(found);
    for (let i = 0; i < pids.length; i++) {
        const one = found[pids[i]];
        if (one.descendant) {
            continue;
        }
        live['l|' + one.kind + '|' + one.pid + '|' + one.start] = one.self;
        total[one.kind] = (total[one.kind] || 0) + one.self;
    }
    for (let i = 0; i < items.length; i++) {
        const key = items[i][0];
        if (key.startsWith('l|') && live[key] === undefined) {
            const kind = key.split('|')[1];
            // delete says which worker saw it go first, so it is added once.
            if (dict.delete(key)) {
                try {
                    dict.incr('d|' + kind, items[i][1], 0);
                } catch (e) {
                    // A full zone: this scrape still answers, without what that process had used.
                }
                total[kind] = (total[kind] || 0) + items[i][1];
            }
        } else if (key.startsWith('d|')) {
            const kind = key.slice(2);
            total[kind] = (total[kind] || 0) + items[i][1];
        }
    }
    const keys = Object.keys(live);
    for (let i = 0; i < keys.length; i++) {
        try {
            dict.set(keys[i], live[keys[i]]);
        } catch (e) {
            // A full zone: the scrape answers all the same.
        }
    }
    return total;
}

// CPU seconds of the whole container from its control group, which also has what short-lived
// processes used (the management API's scripts, the generation at start); -1 where the
// control group cannot be read.
function cgroupSeconds() {
    const v2 = /^usage_usec ([0-9]+)$/m.exec(read('/sys/fs/cgroup/cpu.stat'));
    if (v2) {
        return Number(v2[1]) / 1e6;
    }
    const v1 = read('/sys/fs/cgroup/cpuacct/cpuacct.usage').trim();
    return /^[0-9]+$/.test(v1) ? Number(v1) / 1e9 : -1;
}

function processLabels(kind) {
    const at = kind.indexOf(':');
    return at < 0 ? 'process=' + label(kind) : 'process=' + label(kind.slice(0, at)) + ',ca=' + label(kind.slice(at + 1));
}

// When each CA's CRL was issued and when it runs out, as seconds since the epoch: the file
// gen-crl.sh writes beside the CRL (<out>/ca/<ca>/crl/<ca>.crl.times, "<thisUpdate> <nextUpdate>").
function crlTimes(outDir) {
    const times = {};
    const cas = list(outDir + '/ca');
    for (let i = 0; i < cas.length; i++) {
        const found = /^([0-9]+) ([0-9]+)\s*$/.exec(read(outDir + '/ca/' + cas[i] + '/crl/' + cas[i] + '.crl.times'));
        if (found) {
            times[cas[i]] = [found[1], found[2]];
        }
    }
    return times;
}

// Identities the PKI holds, per issuing CA: <out>/leaves/<family>/<ca>/PNO<CC>-<code>. Those the
// image baked are among them.
function identities(outDir) {
    const count = {};
    const families = list(outDir + '/leaves');
    for (let f = 0; f < families.length; f++) {
        const cas = list(outDir + '/leaves/' + families[f]);
        for (let c = 0; c < cas.length; c++) {
            const held = list(outDir + '/leaves/' + families[f] + '/' + cas[c]);
            let n = 0;
            for (let i = 0; i < held.length; i++) {
                if (held[i].startsWith('PNO')) {
                    n++;
                }
            }
            count[cas[c]] = (count[cas[c]] || 0) + n;
        }
    }
    return count;
}

function render(r) {
    const dict = ngx.shared.pki_metrics;
    const items = dict.items(1000000);
    const requests = {}, responder = {};
    for (let i = 0; i < items.length; i++) {
        const parts = items[i][0].split('|');
        let into, key, labels;
        if (parts[0] === 'r' && parts.length === 6) {
            key = parts.slice(1, 5).join('|');
            into = requests;
            labels = 'listener=' + label(parts[1]) + ',method=' + label(parts[2]) + ',uri=' + label(parts[3])
                + ',status=' + label(parts[4]);
        } else if (parts[0] === 'o' && parts.length === 3) {
            key = parts[1];
            into = responder;
            labels = 'ca=' + label(parts[1]);
        } else {
            continue;
        }
        if (!into[key]) {
            into[key] = { labels: labels, buckets: [], sum: 0 };
        }
        const slot = parts[parts.length - 1];
        if (slot === 'sum') {
            into[key].sum = items[i][1];
        } else {
            into[key].buckets[Number(slot)] = items[i][1];
        }
    }

    const out = [];
    histogram(out, 'http_server_requests_seconds',
        'Requests answered, by listener (http, ocsp, management), method, path template and status; the time is nginx\'s, from the first byte read to the last byte sent.',
        requests);
    histogram(out, 'pki_ocsp_responder_seconds',
        'Time an OCSP request spent at its CA\'s openssl responder, waiting for it included: the part of the request that nginx did not spend itself.',
        responder);

    const runDir = r.variables.pki_run_dir;
    const known = responders(runDir);
    const caOfPort = {};
    const cas = Object.keys(known).sort();
    for (let i = 0; i < cas.length; i++) {
        caOfPort[known[cas[i]].port] = cas[i];
    }
    const found = processes(caOfPort);
    const seconds = cpu(dict, items, found);
    const memory = {};
    let memoryAll = 0, secondsAll = 0;
    const pids = Object.keys(found);
    for (let i = 0; i < pids.length; i++) {
        const one = found[pids[i]];
        memory[one.kind] = (memory[one.kind] || 0) + one.memory;
        memoryAll += one.memory;
        if (one.kind.startsWith('ocsp-responder:') && known[one.kind.slice(15)]) {
            known[one.kind.slice(15)].up = 1;
        }
    }
    const kinds = Object.keys(seconds).sort();
    for (let i = 0; i < kinds.length; i++) {
        secondsAll += seconds[kinds[i]];
    }
    const cgroup = cgroupSeconds();
    if (cgroup >= 0) {
        secondsAll = cgroup;
    }

    out.push('# HELP process_cpu_seconds_total CPU time used by every process of the container together, in seconds: the control group\'s figure, or the sum of the kinds below where it cannot be read.');
    out.push('# TYPE process_cpu_seconds_total counter');
    out.push('process_cpu_seconds_total ' + number(secondsAll));
    out.push('# HELP process_resident_memory_bytes Resident memory of every process of the container together (pages two processes share are counted twice).');
    out.push('# TYPE process_resident_memory_bytes gauge');
    out.push('process_resident_memory_bytes ' + memoryAll);
    out.push('# HELP pki_process_cpu_seconds_total CPU time by kind of long-lived process: nginx, each CA\'s ocsp-responder, fcgiwrap, entrypoint. What the management API runs per request is in process_cpu_seconds_total only.');
    out.push('# TYPE pki_process_cpu_seconds_total counter');
    for (let i = 0; i < kinds.length; i++) {
        out.push('pki_process_cpu_seconds_total{' + processLabels(kinds[i]) + '} ' + number(seconds[kinds[i]]));
    }
    out.push('# HELP pki_process_resident_memory_bytes Resident memory by kind of process.');
    out.push('# TYPE pki_process_resident_memory_bytes gauge');
    const memoryKinds = Object.keys(memory).sort();
    for (let i = 0; i < memoryKinds.length; i++) {
        out.push('pki_process_resident_memory_bytes{' + processLabels(memoryKinds[i]) + '} ' + memory[memoryKinds[i]]);
    }
    out.push('# HELP pki_ocsp_responder_up Whether the CA\'s responder process is running (1) or not (0).');
    out.push('# TYPE pki_ocsp_responder_up gauge');
    for (let i = 0; i < cas.length; i++) {
        out.push('pki_ocsp_responder_up{ca=' + label(cas[i]) + '} ' + known[cas[i]].up);
    }
    out.push('# HELP pki_ocsp_responder_starts_total Times the CA\'s responder was started: once with the container, and again after every certificate its CA issued or revoked.');
    out.push('# TYPE pki_ocsp_responder_starts_total counter');
    for (let i = 0; i < cas.length; i++) {
        out.push('pki_ocsp_responder_starts_total{ca=' + label(cas[i]) + '} ' + known[cas[i]].starts);
    }
    const held = identities(r.variables.pki_out_dir);
    out.push('# HELP pki_identities_issued Identities the PKI holds, by issuing CA: those issued through the management API and those the image baked.');
    out.push('# TYPE pki_identities_issued gauge');
    const issuers = Object.keys(held).sort();
    for (let i = 0; i < issuers.length; i++) {
        out.push('pki_identities_issued{ca=' + label(issuers[i]) + '} ' + held[issuers[i]]);
    }
    const crls = crlTimes(r.variables.pki_out_dir);
    const crlCas = Object.keys(crls).sort();
    out.push('# HELP pki_crl_this_update_timestamp_seconds When the CA\'s current CRL was issued (its thisUpdate), as seconds since the epoch. time() minus this is the age a relying party sees.');
    out.push('# TYPE pki_crl_this_update_timestamp_seconds gauge');
    for (let i = 0; i < crlCas.length; i++) {
        out.push('pki_crl_this_update_timestamp_seconds{ca=' + label(crlCas[i]) + '} ' + crls[crlCas[i]][0]);
    }
    out.push('# HELP pki_crl_next_update_timestamp_seconds When the CA\'s current CRL runs out (its nextUpdate), as seconds since the epoch.');
    out.push('# TYPE pki_crl_next_update_timestamp_seconds gauge');
    for (let i = 0; i < crlCas.length; i++) {
        out.push('pki_crl_next_update_timestamp_seconds{ca=' + label(crlCas[i]) + '} ' + crls[crlCas[i]][1]);
    }

    r.headersOut['Content-Type'] = 'text/plain; version=0.0.4; charset=utf-8';
    r.return(200, out.join('\n') + '\n');
}

export default { observe, render };
