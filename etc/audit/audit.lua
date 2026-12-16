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
local NAMES = { "token", "secret", "passw", "passphrase", "credential", "apikey", "api_key",
                "api-key", "_key", "-key", "auth", "cookie", "bearer" }

local function secretish(name)
  name = name:lower()
  for _, n in ipairs(NAMES) do
    if name:find(n, 1, true) then return true end
  end
  return false
end

-- Prefix, then at least this many of these characters.
local SHAPES = {
  { "sk%-", "[%w_%-]", 16 }, { "gh[pousr]_", "%w", 20 }, { "github_pat_", "[%w_]", 20 },
  { "glpat%-", "[%w_%-]", 16 }, { "xox[abeprs]%-", "[%w%-]", 10 }, { "AKIA", "%w", 16 },
  { "ASIA", "%w", 16 }, { "AIza", "[%w_%-]", 30 }, { "hf_", "%w", 20 }, { "npm_", "%w", 20 },
  { "sy[tr]_", "[%w_]", 16 }, { "eyJ", "[%w_%-%.=]", 30 },
}

-- With its length, because anything can be put after a BEGIN line to hide it here.
local function key_block(k) return "[redacted private key, " .. #k .. " characters]" end

function redact(s)
  s = s:gsub("%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY%-%-%-%-%-.-%-%-%-%-%-END [%u ]*PRIVATE KEY%-%-%-%-%-", key_block)
  s = s:gsub("%-%-%-%-%-BEGIN [%u ]*PRIVATE KEY%-%-%-%-%-.*$", key_block)
  -- Authorization: <scheme> <credential>, to the end of the quoted string or line
  s = s:gsub("([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn][\\\"']*%s*[:=]%s*)[^\"'\r\n]+", "%1" .. M)
  s = s:gsub("([Bb]earer%s+)[%w%._~%+/=%-]+", "%1" .. M)
  -- scheme://user:password@host and scheme://token@host
  s = s:gsub("(://)([^/%s@\"']+)@", function(p, u)
    local user = u:match("^([^:]*):")
    return p .. (user and user .. ":" or "") .. M .. "@"
  end)
  -- curl -u user:password
  s = s:gsub("(%s%-u%s*[\"']?[^%s:\"']+:)[^%s\"']+", "%1" .. M)
  s = s:gsub("(%-%-user[=%s]+[\"']?[^%s:\"']+:)[^%s\"']+", "%1" .. M)
  -- NAME=value, "name": "value", --name=value, then --name value
  local function assigned(name, sep, value)
    if secretish(name) and value ~= "" and value:sub(1, 1) ~= "$" then return name .. sep .. M end
  end
  s = s:gsub("%f[%w_%-%.]([%w_%-%.]+)([\\\"']*%s*[=:]%s*)(\"[^\"]*\")", assigned)
  s = s:gsub("%f[%w_%-%.]([%w_%-%.]+)([\\\"']*%s*[=:]%s*)('[^']*')", assigned)
  s = s:gsub("%f[%w_%-%.]([%w_%-%.]+)([\\\"']*%s*[=:]%s*)([^%s\"'&;,|%)}%[]+)", assigned)
  local function flagged(name, sep, value)
    if secretish(name) and value:sub(1, 1) ~= "-" and value:sub(1, 1) ~= "$" and value:sub(1, 1) ~= "[" then
      return name .. sep .. M
    end
  end
  s = s:gsub("%f[%S](%-%-?[%a][%w_%-]*)(%s+)(\"[^\"]*\")", flagged)
  s = s:gsub("%f[%S](%-%-?[%a][%w_%-]*)(%s+)('[^']*')", flagged)
  s = s:gsub("%f[%S](%-%-?[%a][%w_%-]*)(%s+)([^%s\"']+)", flagged)
  for _, x in ipairs(SHAPES) do
    s = s:gsub("(" .. x[1] .. ")(" .. x[2] .. "+)", function(p, rest)
      if #rest >= x[3] then return p .. M end
    end)
  end
  return s
end

-- A heredoc that cat or tee writes out is a file's contents, so only its size is kept. Any
-- other, `bash <<EOF` or `python - <<EOF`, is itself what ran, and stays.
local function drop_bodies(s)
  local out, pos = {}, 1
  for _ = 1, 20 do
    local a, b, dash, word = s:find("<<(%-?)%s*[\\\"']?([%w_]+)[\"']?", pos)
    if not a then break end
    local nl = s:find("\n", b, true)
    if not nl then break end
    -- the command it belongs to: what follows the last | ; & or newline before it
    local before = s:sub(math.max(1, a - 300), a - 1)
    local cmd = before:match("[^|;&\n]*$"):match("^%s*([%w_%./%-]+)") or ""
    local rest = s:sub(b + 1, nl - 1)          -- `cat <<EOF | bash` runs it after all
    local writes = s:sub(a - 1, a - 1) ~= "<" and (cmd:match("^%-?cat$") or cmd:match("/cat$")
                   or cmd:match("^tee$") or cmd:match("/tee$")) and not rest:find("|", 1, true)
    -- find the closing word, alone on its line
    local p, close_at, close_end = nl + 1, nil, nil
    while p <= #s do
      local e = s:find("\n", p, true) or (#s + 1)
      local l = s:sub(p, e - 1)
      if dash == "-" then l = l:gsub("^\t+", "") end
      if l == word then close_at, close_end = p, e; break end
      p = e + 1
    end
    if writes and close_at then
      out[#out + 1] = s:sub(pos, nl) .. "[" .. (close_at - nl - 1) .. " bytes not kept]\n"
      pos = close_at
      out[#out + 1] = s:sub(pos, close_end - 1)
      pos = close_end
    elseif close_at then
      out[#out + 1] = s:sub(pos, close_end - 1)
      pos = close_end
    else
      out[#out + 1] = s:sub(pos, nl)
      pos = nl + 1
    end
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

local function clean(s)
  return (s:gsub("[%z\1-\8\11-\31\127]", " "))
end

-- --------------------------------------------------------------------- commands --

-- Hermes wraps each command: it restores its shell state, then  eval '<command>'  with each
-- ' written '\'' , then saves the state. Only the command is worth keeping. A wrapper that
-- is not recognised is kept whole, never dropped.
function unwrap(s)
  if not s:find("__hermes_ec=$?", 1, true) then
    if s:find("hermes-snap-", 1, true) and s:find("export -p", 1, true) then return nil end
    return s
  end
  local _, a = s:find("\neval '", 1, true)
  if not a then _, a = s:find("eval '", 1, true) end
  if not a then return s end
  local out, i = {}, a + 1
  while true do
    local q = s:find("'", i, true)
    if not q then return s end
    out[#out + 1] = s:sub(i, q - 1)
    if s:sub(q, q + 3) == "'\\''" then
      out[#out + 1] = "'"
      i = q + 4
    else
      break
    end
  end
  local cmd = table.concat(out)
  local tail = cmd:find("\n\n__hermes_rc=$?", 1, true)
  if tail then cmd = cmd:sub(1, tail - 1) end
  return cmd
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
  local act, at = r.Action, (r.Actor or {}).Attributes or {}
  local out = { kind = "exec", ["container.name"] = at.name, ["hermes.task"] = at["hermes-task-id"],
                ["hermes.profile"] = at["hermes-profile"], ["exec.id"] = (at.execID or ""):sub(1, 12) }
  if act:sub(1, 12) == "exec_create:" then
    local raw = act:sub(13):gsub("^%s+", "")
    local shell, rest = raw:match("^(bash %-l %-c) (.*)$")
    if not shell then shell, rest = raw:match("^(bash %-c) (.*)$") end
    local cmd = unwrap(rest or raw)
    if not cmd then return nil end            -- Hermes reading its own shell state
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
  -- Look-ups through dind's resolver. Port 53 anywhere else is worth seeing.
  if port == 53 and private(dst) then return nil end
  local proto = ({ [1] = "icmp", [6] = "tcp", [17] = "udp" })[r["orig.ip.protocol"]]
                or tostring(r["orig.ip.protocol"])
  local out = { kind = "flow", ["source.address"] = src, ["container.name"] = sandbox_ip[src],
                ["destination.address"] = dst, ["destination.port"] = port,
                ["network.transport"] = proto, ["flow.id"] = tostring(r["ct.id"]) }
  local to = dst .. ":" .. tostring(port) .. "/" .. proto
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

-- Ours, and written to be logged. Everything else may quote what it was handling, so only
-- its warnings are kept.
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
    out.severity_text = level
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
  return 2, 0, { CONTAINER_NAME = r.CONTAINER_NAME, MESSAGE = msg }
end

function shape(tag, ts, r)
  local name, out = r.CONTAINER_NAME or "", nil
  if name == "amphora-dind" and r.Type == "container" and type(r.Action) == "string" then
    out = engine_event(r)
  elseif name == "amphora-dind" and r.Type == "sandbox" then
    if r.ip and r.ip ~= "" then sandbox_ip[r.ip] = (tostring(r.name):gsub("^/", "")) end
    return -1, 0, 0
  elseif name == "amphora-flows" and r["ct.id"] then
    out = flow(r)
  elseif type(r.MESSAGE) == "string" then
    out = plain(name, r.MESSAGE)
  end
  if not out then return -1, 0, 0 end
  out.body = out.body:gsub("%s+$", "")
  out["service.name"] = name
  out.severity_text = out.severity_text or "INFO"
  return 2, 0, out
end
