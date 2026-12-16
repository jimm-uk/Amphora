-- What of the stack's journal is kept, and in what shape. Run by Fluent Bit (LuaJIT).
--
--   join   puts back together a line that conmon split into several journal entries
--   shape  turns one entry into one record, or drops it
--
-- Kept: what the engine was asked to run, connections leaving a sandbox, the relays' sends
-- and refusals, and warnings. Never a message body, a prompt or a command's output.
-- Redaction knows common shapes of secret; it cannot know every one.

local HEAD, TAIL = 6000, 2000      -- of a long command: both ends, so padding hides neither
local SCAN_HEAD, SCAN_TAIL = 49152, 16384   -- what redaction is given of a longer one
local MAX_LINE = 1024 * 1024       -- of a joined journal line

-- The agent chooses what these patterns run over, and Fluent Bit waits for them: a pattern
-- that can start at every character of a long word takes quadratic time, and one 30,000
-- character word once stopped the record for 49 seconds. So a pattern that opens with a
-- repeated class is pinned to the start of a word with %f, and input is capped first.

-- ------------------------------------------------------------------- redaction --

local M = "[redacted]"
-- A name holding one of these, or equal to one of those, has its value masked. Too much
-- masked is the better mistake.
local NAMES = { "token", "secret", "pass", "pwd", "credential", "apikey", "api_key", "api-key",
                "_key", "-key", "auth", "cookie", "bearer", "signature", "private" }
local EXACT = { key = true, sig = true, sid = true, pat = true, jwt = true, otp = true, pin = true }

local function secretish(name)
  name = name:lower()
  if EXACT[name] then return true end
  if name:find("author", 1, true) and not name:find("authoriz", 1, true) then return false end
  for _, n in ipairs(NAMES) do
    if name:find(n, 1, true) then return true end
  end
  return false
end

-- Prefix, then at least this many of these characters.
local SHAPES = {
  { "sk%-", "[%w_%-]", 16 }, { "[srp]k_live_", "%w", 10 }, { "[srp]k_test_", "%w", 10 },
  { "gh[pousr]_", "%w", 20 }, { "github_pat_", "[%w_]", 20 }, { "glpat%-", "[%w_%-]", 16 },
  { "xox[abeprs]%-", "[%w%-]", 10 }, { "xapp%-", "[%w%-]", 10 }, { "AKIA", "%w", 16 },
  { "ASIA", "%w", 16 }, { "AIza", "[%w_%-]", 30 }, { "ya29%.", "[%w_%-%.]", 16 },
  { "hf_", "%w", 20 }, { "npm_", "%w", 20 }, { "pypi%-", "[%w_%-]", 20 }, { "shpat_", "%w", 16 },
  { "dop_v1_", "%w", 20 }, { "AGE%-SECRET%-KEY%-", "%w", 20 }, { "sy[tr]_", "[%w_]", 16 },
  { "eyJ", "[%w_%-%.=]", 30 }, { "%d%d%d%d%d%d+:AA", "[%w_%-]", 20 },
}

-- With its length, because anything can be put after a BEGIN line to hide it here.
local function key_block(k) return "[redacted private key, " .. #k .. " characters]" end

-- From a BEGIN line to its END line, or to the end of the text. Steps forward only: as one
-- pattern it searched to the end again from every BEGIN.
local function mask_keys(s)
  local out, pos = {}, 1
  while true do
    local a, b = s:find("%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY[%u ]*%-%-%-%-%-", pos)
    if not a then break end
    local c, d = s:find("-----END ", b - 4, true)
    if c then _, d = s:find("-----", d + 1, true) end
    d = d or #s
    out[#out + 1] = s:sub(pos, a - 1) .. key_block(s:sub(a, d))
    pos = d + 1
  end
  out[#out + 1] = s:sub(pos)
  return table.concat(out)
end

-- Where the value starting at i ends, or nil when it is a variable or empty and so says
-- nothing. to_end: a header, whose value is everything up to the closing quote or line end.
local function value_end(s, i, to_end)
  local two, one = s:sub(i, i + 1), s:sub(i, i)
  local e
  if two == '\\"' or two == "\\'" then
    e = s:find(two, i + 2, true)
    return e and e + 1 or #s
  elseif one == '"' or one == "'" then
    e = s:find(one, i + 1, true)
    return e or #s
  end
  local var = s:match("^%$[%w_]+()", i) or s:match("^%${[%w_]+}()", i)
  if var and (var > #s or s:find("^[%s\"'&;,|)}]", var)) then return nil end
  if two == "$(" then return nil end
  if to_end then e = s:find("[\"'\r\n]", i) else e = s:find("[%s\"'&;,|)}<>\\]", i) end
  e = e and e - 1 or #s
  if e < i then return nil end
  return e
end

-- Walks the matches of a pattern capturing a name and the position after its separator, and
-- masks the value after each secret-looking name. Anything else is stepped over by name
-- only, so that a value is never swallowed as part of what came before it.
local function mask_values(s, pattern)
  local out, from, pos = {}, 1, 1
  while true do
    local a, b, name = s:find(pattern, pos)
    if not a then break end
    pos = b + 1
    if secretish(name) then
      local l = name:lower()
      local e = value_end(s, b + 1, l:find("cookie", 1, true) or l:find("authoriz", 1, true))
      if e then
        out[#out + 1] = s:sub(from, b) .. M
        from, pos = e + 1, e + 1
      end
    else
      pos = math.max(a + 1, b)           -- the last character may open the next match
    end
  end
  out[#out + 1] = s:sub(from)
  return table.concat(out)
end

function redact(s)
  s = mask_keys(s)
  -- scheme://user:password@host and scheme://token@host
  s = s:gsub("(://)([^/%s@\"']+)@", function(p, u)
    local user = u:match("^([^:]*):")
    return p .. (user and user .. ":" or "") .. M .. "@"
  end)
  -- curl -u user:password
  s = s:gsub("(%s%-u%s*[\"']?[^%s:\"']+:)[^%s\"']+", "%1" .. M)
  s = s:gsub("(%-%-user[=%s]+[\"']?[^%s:\"']+:)[^%s\"']+", "%1" .. M)
  -- NAME=value, "name": "value", --name=value, ?name=value, Header: value
  s = mask_values(s, "%f[%w_%-%.]([%w_%-%.]+)[\\\"']*%s*[=:]%s*")
  -- --name value, and ["--name", "value"]
  s = mask_values(" " .. s, "[%s\"'%[(,]%-%-?([%a][%w_%-]*)[\"',]*%s+"):sub(2)
  s = s:gsub("([Bb][Ee][Aa][Rr][Ee][Rr]%s+)[%w%._~%+/=%-]+", "%1" .. M)
  -- -p is a password to these, and a port to most others
  if s:find("sshpass", 1, true) or s:find("login", 1, true) or s:find("mysql", 1, true)
     or s:find("mariadb", 1, true) then
    s = s:gsub("(%s%-p%s*)[^%s]+", "%1" .. M)
  end
  -- a password piped in
  if s:find("-stdin", 1, true) or s:find("sudo -S", 1, true) or s:find("chpasswd", 1, true) then
    s = s:gsub("(%f[%w]echo%s+)[^|\n]+", "%1" .. M .. " ")
    s = s:gsub("(%f[%w]printf%s+)[^|\n]+", "%1" .. M .. " ")
    s = s:gsub("(<<<%s*)[^\n]+", "%1" .. M)
  end
  for _, x in ipairs(SHAPES) do
    s = s:gsub("%f[%w](" .. x[1] .. ")(" .. x[2] .. "+)", function(p, rest)
      if #rest >= x[3] then return p .. M end
    end)
  end
  return s
end

-- What `cat <<EOF > file` or tee writes is a file's contents, so only its size is kept. But
-- a body taken out of the record is a place to hide a command, and this is no shell parser:
-- `cat "<<X"`, a comment or an open quote all look like a heredoc and are not one. So it is
-- done only where everything before it, and the rest of its line, is too plain to mislead.
-- Everything else is kept, redacted.
local function drop_bodies(s)
  local out, pos, shell = {}, 1, ""
  for _ = 1, 20 do
    local a, b, dash, quote, word = s:find("<<(%-?)%s*([\"']?)([%w_]+)", pos)
    if not a then break end
    if quote ~= "" then
      if s:sub(b + 1, b + 1) ~= quote then break end
      b = b + 1
    end
    local nl = s:find("\n", b, true)
    if not nl then break end
    local before, rest = s:sub(pos, a - 1), s:sub(b + 1, nl - 1)
    shell = shell .. before
    local cmd = before:sub(-300):match("[^|;&\n]*$"):match("^%s*([%a]+)%f[%s%z]")
    if (cmd ~= "cat" and cmd ~= "tee") or shell:find("[^%w%s_%./,~>:@%+|;&%-]")
       or shell:find("alias", 1, true) or shell:find("exec", 1, true)
       or rest:find("[^%w%s_%./~>%-]") then break end
    local p, close_at, close_end = nl + 1, nil, nil
    while p <= #s do
      local e = s:find("\n", p, true) or (#s + 1)
      local l = s:sub(p, e - 1)
      if dash == "-" then l = l:gsub("^\t+", "") end
      if l == word then close_at, close_end = p, e; break end
      p = e + 1
    end
    if not close_at then break end
    out[#out + 1] = s:sub(pos, nl) .. "[" .. (close_at - nl - 1) .. " bytes not kept]\n"
                    .. s:sub(close_at, close_end - 1)
    pos, shell = close_end, shell .. rest .. "\n"
  end
  out[#out + 1] = s:sub(pos)
  return table.concat(out)
end

-- Phone numbers and addresses, in everything but commands.
local function mask_people(s)
  s = s:gsub("(%+%d%d)(%d%d%d%d+)(%d%d)", "%1…%3")
  s = s:gsub("%f[%w%._%%%+%-]([%w])[%w%._%%%+%-]*@([%w%-]+%.[%w%.%-]+)", "%1…@%2")
  return s
end

-- Nothing that could drive a terminal or reorder what it shows: control characters, their
-- two-byte forms, and Unicode's direction overrides.
local function clean(s)
  s = s:gsub("[%z\1-\8\11-\31\127]", " "):gsub("\194[\128-\159]", " ")
  return (s:gsub("\226\128[\142\143\170-\174]", " "):gsub("\226\129[\166-\169]", " "))
end

-- --------------------------------------------------------------------- commands --

-- Hermes wraps each command: it restores its shell state, changes folder, then runs
-- eval '<command>'  with each ' written '\'' , then saves the state. Only the command is
-- worth keeping. The agent controls the command and the folder's name, so it can put text
-- that looks like the wrapper in both: the eval taken is one whose closing quote is followed
-- by the wrapper's own next line, which neither can produce unescaped, and the trailer is
-- removed only from the very end. A wrapper not recognised is kept whole.
local RC = '\n\n__hermes_rc=$? __hermes_ps=("${PIPESTATUS[@]}"); (exit $__hermes_rc) && :'

function unwrap(s)
  local from = 1
  for _ = 1, 50 do
    local _, a = s:find("\neval '", from, true)
    if not a then return s end
    local out, i = {}, a + 1
    while true do
      local q = s:find("'", i, true)
      if not q then return s end
      out[#out + 1] = s:sub(i, q - 1)
      if s:sub(q, q + 3) ~= "'\\''" then
        i = q + 1
        break
      end
      out[#out + 1] = "'"
      i = q + 4
    end
    if s:find("^[ %d<>&%-]*\n__hermes_ec=%$%?\n", i) then
      local cmd = table.concat(out)
      if cmd:sub(-#RC) == RC then cmd = cmd:sub(1, -#RC - 1) end
      return cmd
    end
    from = a
  end
  return s
end

local function command(s)
  local len = #s
  if len > SCAN_HEAD + SCAN_TAIL then
    local last = s:sub(-SCAN_TAIL):gsub("^.-%-%-%-%-%-END [%u ]*PRIVATE KEY%-%-%-%-%-", M)
    s = clean(redact(drop_bodies(s:sub(1, SCAN_HEAD)))) .. " [cut] " .. clean(redact(last))
  else
    s = clean(redact(drop_bodies(s)))
  end
  if #s > HEAD + TAIL then
    s = s:sub(1, HEAD) .. " [" .. (#s - HEAD - TAIL) .. " characters cut] " .. s:sub(-TAIL)
  end
  return s, len
end

-- ----------------------------------------------------------------------- records --

local sandbox_ip = {}              -- a sandbox's address -> its name

local function private(ip)
  local a, b = ip:match("^(%d+)%.(%d+)%.")
  a, b = tonumber(a), tonumber(b)
  return not a or a == 10 or a == 127 or a == 0 or (a == 169 and b == 254) or (a == 192 and b == 168)
    or (a == 172 and b >= 16 and b <= 31) or (a == 100 and b >= 64 and b <= 127)
end

local function engine_event(r)
  local act, at = r.Action, r.Actor.Attributes
  local out = { kind = "exec", ["container.name"] = at.name, ["hermes.task"] = at["hermes-task-id"],
                ["hermes.profile"] = at["hermes-profile"], ["exec.id"] = tostring(at.execID or ""):sub(1, 12) }
  if act:sub(1, 12) == "exec_create:" then
    local raw = act:sub(13):gsub("^%s+", "")
    local shell, rest = raw:match("^(bash %-l %-c) (.*)$")
    if not shell then shell, rest = raw:match("^(bash %-c) (.*)$") end
    local cmd = unwrap(rest or raw)
    out["process.command_line"], out["process.command_length"] = command(cmd)
    out.body = out["process.command_line"]
  elseif act == "exec_die" then
    out["process.exit.code"] = tonumber(at.exitCode)
    out.body = "exit " .. tostring(at.exitCode)
  elseif act == "start" or act == "die" then
    out.kind = "sandbox"
    out["container.image.name"] = at.image
    out.body = "container " .. tostring(at.name) .. (act == "start" and " started" or " stopped")
    out["exec.id"] = nil
  else
    return nil
  end
  return out
end

local function flow(r)
  local src, dst, port = r.src_ip, r.dest_ip, r["orig.l4.dport"]
  if not src or not dst then return nil end
  -- dind's own traffic is not translated on the way out; a sandbox's is.
  if src == r["reply.ip.daddr.str"] then return nil end
  -- Look-ups through dind's resolver: one line each, when they end. They are kept because
  -- data can leave in the names asked for.
  if port == 53 and private(dst) and r["ct.event"] ~= 4 then return nil end
  local proto = ({ [1] = "icmp", [6] = "tcp", [17] = "udp" })[r["orig.ip.protocol"]]
                or tostring(r["orig.ip.protocol"])
  local out = { kind = "flow", ["source.address"] = src, ["container.name"] = sandbox_ip[src],
                ["destination.address"] = dst, ["destination.port"] = port,
                ["network.transport"] = proto, ["flow.id"] = tostring(r["ct.id"]) }
  local to = dst .. (port and ":" .. tostring(port) or "") .. "/" .. proto
  if r["ct.event"] == 4 then
    out["flow.state"] = "closed"
    out["flow.bytes_sent"], out["flow.bytes_received"] = r["orig.raw.pktlen"], r["reply.raw.pktlen"]
    out.body = "closed " .. to .. " sent " .. tostring(r["orig.raw.pktlen"]) .. " received "
               .. tostring(r["reply.raw.pktlen"])
  else
    out["flow.state"] = "open"
    out.body = "open " .. to
  end
  return out
end

-- Ours, and written to be logged. Of the rest, warnings. The engine's and ulogd's are kept
-- as they are; Hermes, signal-cli, the homeserver and the search engine can quote a message
-- or a query in theirs, so of those only the level and the module are: `amphoractl logs
-- <name> --since` has the text, from the machine's journal.
local OURS = { ["amphora-mail"] = "email", ["amphora-signal-relay"] = "signal", ["amphora-feeds"] = true }

local function plain(name, msg)
  local out = { kind = "log" }
  local channel = OURS[name]
  if channel then
    if channel ~= true then
      if msg:find("^relayed to ") or msg:find("^sent to ") then
        out.kind = "send"
      elseif msg:find("^refused") then
        out.kind = "refused"
      elseif msg:find("^upstream refused") or msg:find("^daemon unreachable") then
        out.kind, out.severity_text = "send", "ERROR"
      end
      if out.kind ~= "log" then out.channel = channel end
    end
  else
    local level = msg:match("%f[%a](CRITICAL)%f[%A]") or msg:match("%f[%a](FATAL)%f[%A]")
      or msg:match("%f[%a](ERROR)%f[%A]") or msg:match("%f[%a](WARN)I?N?G?%f[%A]")
      or (msg:find("level=error", 1, true) and "ERROR") or (msg:find("level=fatal", 1, true) and "FATAL")
      or (msg:find("level=warn", 1, true) and "WARN")
      or (msg:find("^watchdog:") and "WARN") or (msg:find("^amphora:") and "WARN")
      or (msg:find("Connection closed unexpectedly", 1, true) and "WARN")
    if not level then return nil end
    out.severity_text = level == "WARNING" and "WARN" or level
    if name ~= "amphora-dind" and name ~= "amphora-flows" then
      local module = msg:sub(1, 400):match("%f[%a][A-Z]+%f[%A][%s%]:]*([%a_][%w_]*%.[%w_%.]+)%f[^%w_%.]")
      out.body = level .. (module and " in " .. module or "") .. " (text not kept)"
      return out
    end
  end
  if #msg > 4000 then msg = msg:sub(1, 4000) .. " [cut]" end
  msg = clean(mask_people(redact(msg)))
  out.body = msg
  return out
end

-- ------------------------------------------------------------------- entry points --

local held = {}                    -- container id -> pieces of a line not yet finished

function join(tag, ts, r)
  local id, msg = r.CONTAINER_ID_FULL or r.CONTAINER_NAME or "", r.MESSAGE
  if type(msg) ~= "string" then return -1, 0, 0 end
  -- A flood can outrun the journal's limit, and what it drops is gone. Say how much.
  if not r.CONTAINER_NAME then
    if r.SYSLOG_IDENTIFIER == "systemd-journald" and msg:find("^Suppressed %d+ messages") then
      return 2, 0, { CONTAINER_NAME = "journald", TEXT = msg }
    end
    return -1, 0, 0
  end
  local h = held[id]
  if r.CONTAINER_PARTIAL_MESSAGE == "true" then
    h = h or { n = 0 }
    if h.n < MAX_LINE then h[#h + 1] = msg; h.n = h.n + #msg else h.cut = true end
    held[id] = h
    return -1, 0, 0
  end
  if h then
    h[#h + 1] = msg
    held[id] = nil
    msg = table.concat(h)
    -- Too long to be parsed whole: say that something was there, rather than nothing.
    if h.cut then msg = "amphora: a line over " .. MAX_LINE .. " bytes was dropped from the record" end
  end
  -- Only these two print JSON of a known shape. Any other container's line goes on under a
  -- key the JSON parser does not read, or it could overwrite the name it is judged by.
  local name = r.CONTAINER_NAME
  local key = (name == "amphora-dind" or name == "amphora-flows") and "MESSAGE" or "TEXT"
  return 2, 0, { CONTAINER_NAME = name, [key] = msg }
end

local function record(r)
  local name, out = r.CONTAINER_NAME or "", nil
  if name == "amphora-dind" and r.Type == "container" and type(r.Action) == "string" then
    out = engine_event(r)
  elseif name == "amphora-dind" and r.Type == "sandbox" then
    if r.ip and r.ip ~= "" then sandbox_ip[r.ip] = (tostring(r.name):gsub("^/", "")) end
    return nil
  elseif name == "amphora-flows" and r["ct.id"] then
    out = flow(r)
  elseif name == "journald" then
    out = { kind = "gap", severity_text = "ERROR", body = clean(r.TEXT) }
  elseif type(r.TEXT or r.MESSAGE) == "string" then
    out = plain(name, r.TEXT or r.MESSAGE)
  end
  if not out then return nil end
  out.body = out.body:gsub("%s+$", "")
  out["service.name"] = name
  out.severity_text = out.severity_text or "INFO"
  return out
end

-- Fluent Bit passes a record on untouched when its filter fails, which here would be an
-- unredacted one. So a failure is itself the record.
function shape(tag, ts, r)
  local ok, out = pcall(record, r)
  if not ok then
    out = { kind = "log", ["service.name"] = tostring(r.CONTAINER_NAME), severity_text = "ERROR",
            body = "amphora: a record could not be read, and was not kept" }
  end
  if not out then return -1, 0, 0 end
  return 2, 0, out
end
