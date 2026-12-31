# =============================================================================
# world.mojo: the state of the engine in memory, behind `fake.Scripted`.
#
# The port of the `State` and `Container` of crates/js-agent/tests/agent/
# cli_runtime/scripted.rs: the containers and volumes that exist, every call
# made, and what the `docker` command line answers to `create`, `start`,
# `inspect`, `ps`, `stop`, `rm`, `volume` and `info` (the arguments are read
# the way the real program reads them), with the switches a test sets to make
# it fail, say something else, or report the mounts of a container other than
# the ones it was asked for.
# =============================================================================

from std.collections import Dict

from hostkeeper_hook.runner import RunFailed
from json import write_json_string

from js_agent_host.text import split_on
from js_types import TextMap

comptime WORLD_PID: UInt32 = 4000
"""The process id the engine gives a running container."""


def _hex64(n: Int) -> String:
    """`n` as 64 lower-case hexadecimal digits."""
    var digits = String("0123456789abcdef")
    var out = String()
    var rest = n
    while rest > 0:
        var joined = String(digits[byte = rest % 16 : rest % 16 + 1]) + out
        out = joined^
        rest //= 16
    return "0" * (64 - out.byte_length()) + out


def _json(text: String) -> String:
    var buf = List[UInt8]()
    write_json_string(buf, text)
    return String(unsafe_from_utf8=Span(buf))


def _bool(value: Bool) -> String:
    if value:
        return "true"
    return "false"


def _values(args: List[String], flag: String) -> List[String]:
    """The values of every `flag` in `args`."""
    var out = List[String]()
    for i in range(len(args) - 1):
        if args[i] == flag:
            out.append(args[i + 1].copy())
    return out^


def has_word(args: List[String], word: String) -> Bool:
    for arg in args:
        if arg == word:
            return True
    return False


def _name_matches(pattern: String, name: String) -> Bool:
    """Whether the engine's `name` filter `pattern` (a regular expression)
    matches `name`, for the patterns the agent writes: anchored at both ends,
    `\\.` a dot and a bare `.` any one character."""
    if not pattern.startswith("^") or not pattern.endswith("$") or pattern.byte_length() < 2:
        return False
    var body = pattern.as_bytes()[1 : pattern.byte_length() - 1]
    var have = name.as_bytes()
    var at = 0
    var k = 0
    while k < len(body):
        if at >= len(have):
            return False
        if body[k] == 92:
            k += 1
            if k >= len(body) or body[k] != have[at]:
                return False
        elif body[k] != 46 and body[k] != have[at]:
            return False
        k += 1
        at += 1
    return at == len(have)


struct _Bind(Copyable, Movable):
    var source: String
    var destination: String
    var writable: Bool

    def __init__(out self, var source: String, var destination: String, writable: Bool):
        self.source = source^
        self.destination = destination^
        self.writable = writable


struct _Volume(Copyable, Movable):
    var name: String
    var destination: String
    var driver: String
    var writable: Bool
    var options: TextMap

    def __init__(out self):
        self.name = String()
        self.destination = String()
        self.driver = String()
        self.writable = True
        self.options = TextMap()


struct _Container(Copyable, Movable):
    var id: String
    var name: String
    var labels: TextMap
    var create: List[String]
    var binds: List[_Bind]
    var options: List[List[String]]
    var volume: String
    var started: Bool
    var has_exit: Bool
    var code: Int
    var oom: Bool
    var labels_text: Optional[String]
    var status_text: Optional[String]

    def __init__(out self, var id: String, var name: String, var labels: TextMap, started: Bool):
        self.id = id^
        self.name = name^
        self.labels = labels^
        self.create = List[String]()
        self.binds = List[_Bind]()
        self.options = List[List[String]]()
        self.volume = String()
        self.started = started
        self.has_exit = False
        self.code = 0
        self.oom = False
        self.labels_text = None
        self.status_text = None

    def state(self) -> String:
        if not self.started:
            return "created"
        if self.has_exit:
            return "exited"
        return "running"


struct StreamCall(Copyable, Movable):
    """One `run_streams` call the scripted engine was given."""

    var keep: Int
    """The most bytes of each stream the caller keeps."""
    var limit_ms: Int
    """The time limit the caller gave the call."""
    var env: List[String]
    """The environment of the call."""

    def __init__(out self, keep: Int, limit_ms: Int, var env: List[String]):
        self.keep = keep
        self.limit_ms = limit_ms
        self.env = env^


struct _World(Movable):
    var version: String
    var containers: List[_Container]
    var volumes: List[_Volume]
    var next: Int
    var calls: List[List[String]]
    var has_env: List[Bool]
    var failing: Dict[String, Int]
    var says: Dict[String, String]
    var says_once: Dict[String, String]
    var prefaces: Dict[String, String]
    var ambiguous: Bool
    var pid_says: Optional[String]
    var pid_fails: Int
    var pid_queue: List[String]
    var pid_next: Int
    var last_failed: String
    var streams_out: Optional[String]
    var streams_err: String
    var streams_dropped: Bool
    var streams_calls: List[StreamCall]
    var bind_source: Bool
    var bind_writable: Bool
    var bind_target: Bool
    var extra_bind: Bool
    var drop_last: Bool
    var reverse: Bool
    var options_remove: Bool
    var options_extend: Bool
    var volume_option: Bool
    var volume_driver: Bool
    var volume_read_only: Bool
    var volume_destination: Bool

    def __init__(out self, var version: String):
        self.version = version^
        self.containers = List[_Container]()
        self.volumes = List[_Volume]()
        self.next = 0
        self.calls = List[List[String]]()
        self.has_env = List[Bool]()
        self.failing = Dict[String, Int]()
        self.says = Dict[String, String]()
        self.says_once = Dict[String, String]()
        self.prefaces = Dict[String, String]()
        self.ambiguous = False
        self.pid_says = None
        self.pid_fails = 0
        self.pid_queue = List[String]()
        self.pid_next = 0
        self.last_failed = String()
        self.streams_out = None
        self.streams_err = String()
        self.streams_dropped = False
        self.streams_calls = List[StreamCall]()
        self.bind_source = False
        self.bind_writable = False
        self.bind_target = False
        self.extra_bind = False
        self.drop_last = False
        self.reverse = False
        self.options_remove = False
        self.options_extend = False
        self.volume_option = False
        self.volume_driver = False
        self.volume_read_only = False
        self.volume_destination = False

    def resolve(self, key: String) -> Int:
        """The place of the container whose id or name is `key`, or -1."""
        for i in range(len(self.containers)):
            if self.containers[i].id == key:
                return i
        for i in range(len(self.containers)):
            if self.containers[i].name == key:
                return i
        return -1

    def volume_at(self, name: String) -> Int:
        for i in range(len(self.volumes)):
            if self.volumes[i].name == name:
                return i
        return -1

    def add(mut self, var name: String, var labels: TextMap, started: Bool) -> Int:
        self.next += 1
        var id = _hex64(self.next)
        if name == "":
            name = "leaked-" + String(self.next)
        self.containers.append(_Container(id^, name^, labels^, started))
        return len(self.containers) - 1

    def create(mut self, args: List[String]) -> String:
        var labels = TextMap()
        for pair in _values(args, "--label"):
            var at = pair.find("=").or_else(-1)
            if at >= 0:
                _ = labels.insert(String(pair[byte=0:at]), String(pair[byte = at + 1 :]))
        var names = _values(args, "--name")
        var name = "auto-" + String(self.next + 1)
        if len(names) > 0:
            name = names[0].copy()
        var at = self.add(name^, labels^, False)
        self.containers[at].create = args.copy()
        var binds = List[_Bind]()
        var options = List[List[String]]()
        var volume = Optional[_Volume](None)
        for value in _values(args, "--mount"):
            if value.startswith("type=bind,"):
                var item = _Bind(String(), String(), True)
                var named = List[String]()
                for field in split_on(value, UInt8(ord(","))):
                    if field.startswith("src="):
                        item.source = String(field[byte=4:])
                    elif field.startswith("dst="):
                        item.destination = String(field[byte=4:])
                    elif field == "readonly":
                        item.writable = False
                        named.append("ro")
                    elif field == "nosuid" or field == "nodev":
                        named.append(field.copy())
                named.append("rbind")
                binds.append(item^)
                options.append(named^)
            elif value.startswith("type=volume,"):
                volume = Optional[_Volume](self.volume_of(value))
        self.tamper_binds(binds, options)
        self.containers[at].binds = binds^
        self.containers[at].options = options^
        if volume:
            var made = volume.value().copy()
            made.name = _hex64(0xFEED + self.next)
            self.tamper_volume(made)
            self.containers[at].volume = made.name.copy()
            self.volumes.append(made^)
        return self.containers[at].id + "\n"

    def volume_of(self, value: String) -> _Volume:
        """The volume a `--mount type=volume,..` value asks for: the fields of
        a CSV record, where a field in double quotes may hold commas."""
        var fields = List[String]()
        var field = String()
        var quoted = False
        for byte in value.as_bytes():
            if byte == 34:
                quoted = not quoted
            elif byte == 44 and not quoted:
                fields.append(field^)
                field = String()
            else:
                field += chr(Int(byte))
        fields.append(field^)
        var out = _Volume()
        for item in fields:
            if item.startswith("dst="):
                out.destination = String(item[byte=4:])
            elif item.startswith("volume-driver="):
                out.driver = String(item[byte=14:])
            elif item.startswith("volume-opt="):
                var pair = String(item[byte=11:])
                var at = pair.find("=").or_else(-1)
                _ = out.options.insert(String(pair[byte=0:at]), String(pair[byte = at + 1 :]))
        return out^

    def tamper_binds(self, mut binds: List[_Bind], mut options: List[List[String]]):
        """Changes the binds and their options as the switches say."""
        if len(binds) > 0:
            if self.bind_source:
                binds[0].source = "/etc"
            if self.bind_writable:
                binds[0].writable = True
            if self.bind_target:
                binds[0].destination = "/mnt/data/x"
        if self.extra_bind:
            binds.append(_Bind("/", "/host", True))
        if self.drop_last and len(binds) > 0:
            _ = binds.pop()
        if self.reverse:
            var turned = List[_Bind]()
            for i in range(len(binds)):
                turned.append(binds[len(binds) - 1 - i].copy())
            binds = turned^
        if len(options) > 0:
            if self.options_remove:
                var kept = List[String]()
                for option in options[0]:
                    if option != "nosuid":
                        kept.append(option.copy())
                options[0] = kept^
            if self.options_extend:
                options[0].append("rprivate")
                options[0].append("relatime")

    def tamper_volume(self, mut volume: _Volume):
        """Changes the volume as the switches say."""
        if self.volume_option:
            _ = volume.options.insert("device", "/etc")
        if self.volume_driver:
            volume.driver = "other"
        if self.volume_read_only:
            volume.writable = False
        if self.volume_destination:
            volume.destination = "/other"
        if self.options_remove:
            _ = volume.options.insert("o", "bind,nodev")
        if self.options_extend:
            _ = volume.options.insert("size", "1g")

    def mounts(self, c: _Container) -> String:
        var parts = List[String]()
        for i in range(len(c.binds)):
            var listed = List[String]()
            if i < len(c.options):
                for option in c.options[i]:
                    listed.append(_json(option))
            parts.append(
                '{"Type":"bind","Source":' + _json(c.binds[i].source) + ',"Destination":'
                + _json(c.binds[i].destination) + ',"Mode":"","Options":[' + String(",").join(listed)
                + '],"RW":' + _bool(c.binds[i].writable) + ',"Propagation":"rprivate"}'
            )
        var at = self.volume_at(c.volume)
        if at >= 0:
            ref v = self.volumes[at]
            parts.append(
                '{"Type":"volume","Name":' + _json(v.name) + ',"Driver":' + _json(v.driver) + ',"Source":'
                + _json("/var/lib/engine/volumes/" + v.name + "/_data") + ',"Destination":' + _json(v.destination)
                + ',"Mode":"z","RW":' + _bool(v.writable) + ',"Propagation":""}'
            )
        parts.append('{"Type":"tmpfs","Source":"","Destination":"/tmp","Mode":"","RW":true}')
        return "[" + String(",").join(parts) + "]"

    def inspect(self, args: List[String], c: _Container) -> String:
        var format = _values(args, "--format")[0].copy()
        var state = c.state()
        if "State.Pid" in format:
            var pid = String(WORLD_PID) if state == "running" else String(0)
            if self.pid_says:
                return self.pid_says.value().copy()
            return pid + " " + state + "\n"
        if "Mounts" in format:
            return self.mounts(c) + "\n"
        if "Config.Labels" in format:
            var labels = String("{")
            var keys = c.labels.keys()
            for i in range(len(keys)):
                if i > 0:
                    labels += ","
                labels += _json(keys[i]) + ":" + _json(c.labels.get(keys[i]).value())
            labels += "}"
            if c.labels_text:
                labels = c.labels_text.value().copy()
            if c.status_text:
                state = c.status_text.value().copy()
            return state + " " + labels + "\n"
        if not c.has_exit:
            return state + " 0 false\n"
        return "exited " + String(c.code) + " " + _bool(c.oom) + "\n"

    def ps(self, args: List[String]) -> String:
        var wanted = _values(args, "--filter")
        var out = String()
        for c in self.containers:
            var ok = True
            for filter in wanted:
                var at = filter.find("=").or_else(-1)
                var key = String(filter[byte=0:at]) if at >= 0 else String()
                var rest = String(filter[byte = at + 1 :]) if at >= 0 else String()
                if key == "id":
                    ok = ok and c.id.startswith(rest)
                elif key == "name":
                    ok = ok and _name_matches(rest, c.name)
                elif key == "label":
                    var eq = rest.find("=").or_else(-1)
                    if eq >= 0:
                        var held = c.labels.get(String(rest[byte=0:eq]))
                        ok = ok and Bool(held) and held.value() == String(rest[byte = eq + 1 :])
                    else:
                        ok = ok and c.labels.contains(rest)
                else:
                    ok = False
            if ok:
                out += c.id + "\n"
        return out^

    def fail(mut self, program: String) raises RunFailed -> String:
        self.last_failed = program + ": exit status: 1"
        raise RunFailed(self.last_failed.copy())

    def exec(mut self, program: String, args: List[String], given_env: Bool) raises RunFailed -> String:
        self.calls.append(args.copy())
        self.has_env.append(given_env)
        var sub = args[0].copy()
        var looks_at_pid = sub == "inspect" and "State.Pid" in _values(args, "--format")[0]
        if looks_at_pid and self.pid_fails > 0:
            self.pid_fails -= 1
            return self.fail(program)
        if looks_at_pid and self.pid_next < len(self.pid_queue):
            self.pid_next += 1
            return self.pid_queue[self.pid_next - 1].copy()
        var left = self.failing.get(sub)
        if left and left.value() > 0:
            self.failing[sub] = left.value() - 1
            return self.fail(program)
        if sub == "--version":
            return self.version.copy()
        if sub in self.says_once:
            var once = self.says_once.pop(sub, String())
            return once^
        if sub in self.says:
            return self.says.get(sub).value().copy()
        # A `stop` of several containers stops every one it knows and, as the engines do, fails when one of them
        # is not there.
        var listed = List[String]()
        var after = False
        for arg in args:
            if after:
                listed.append(arg.copy())
            after = after or arg == "--"
        if sub == "stop" and len(listed) > 1:
            var stopped = String()
            var missing = False
            for key in listed:
                var at = self.resolve(key)
                if at < 0:
                    missing = True
                else:
                    if not self.containers[at].has_exit:
                        self.containers[at].has_exit = True
                        self.containers[at].code = 137
                    stopped += self.containers[at].id + "\n"
            if missing:
                return self.fail(program)
            return stopped^
        var key = args[len(args) - 1].copy()
        var at = self.resolve(key)
        if sub == "create":
            var names = _values(args, "--name")
            if len(names) > 0 and self.resolve(names[0]) >= 0:
                return self.fail(program)
            var preface = String()
            if "create" in self.prefaces:
                preface = self.prefaces.get("create").value().copy()
            var printed = self.create(args)
            if self.ambiguous:
                self.ambiguous = False
                return self.fail(program)
            return preface + printed
        if sub == "ps":
            return self.ps(args)
        if sub == "volume":
            var found = self.volume_at(key)
            if len(args) > 1 and args[1] == "inspect" and found >= 0:
                var text = String("{")
                var keys = self.volumes[found].options.keys()
                for i in range(len(keys)):
                    if i > 0:
                        text += ","
                    text += _json(keys[i]) + ":" + _json(self.volumes[found].options.get(keys[i]).value())
                return text + "}\n"
            return self.fail(program)
        if sub == "info":
            return "true\n"
        if at < 0:
            return self.fail(program)
        if sub == "logs":
            return String()
        if sub == "start":
            self.containers[at].started = True
            return self.containers[at].id + "\n"
        if sub == "inspect":
            return self.inspect(args, self.containers[at])
        if sub == "stop":
            if not self.containers[at].has_exit:
                self.containers[at].has_exit = True
                self.containers[at].code = 137
            return self.containers[at].id + "\n"
        if sub == "rm":
            var id = self.containers[at].id.copy()
            var volume = self.containers[at].volume.copy()
            _ = self.containers.pop(at)
            var held = self.volume_at(volume)
            if held >= 0 and has_word(args, "--volumes"):
                _ = self.volumes.pop(held)
            return id + "\n"
        return self.fail(program)
