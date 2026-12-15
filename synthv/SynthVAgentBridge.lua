-- SynthV Agent Bridge
-- Persistent, file-based IPC executor for Synthesizer V Studio 2 Pro.
-- SPDX-License-Identifier: Apache-2.0

local RUNNING_SCRIPT_FILE = nil
if debug and debug.getinfo then
    local chunkInfo = debug.getinfo(1, "S")
    local chunkSource = chunkInfo and chunkInfo.source or nil
    if type(chunkSource) == "string" and chunkSource:sub(1, 1) == "@" then
        RUNNING_SCRIPT_FILE = chunkSource:sub(2)
    end
end

local SCRIPT_NAME = "Start SynthV Agent Bridge"
local BRIDGE_VERSION = "0.3.2"
local PROTOCOL_VERSION = 3
local EXECUTOR_BUILD_ID = "__SYNTHV_AGENT_EXECUTOR_BUILD_ID__"
local MIN_EDITOR_VERSION = 131330 -- Synthesizer V Studio 2.1.2
local POLL_INTERVAL_MS = 25
local HEARTBEAT_EVERY_POLLS = 40
local SESSION_CHECK_EVERY_POLLS = 10
local MAX_REQUEST_BYTES = 8 * 1024 * 1024
local MAX_SAFE_INTEGER = 9007199254740991

local json = {}
local JSON_ARRAY_MT = {}
local JSON_NULL = {}
json.null = JSON_NULL

local RUNTIME_STATE_KEY = "__SYNTHV_AGENT_BRIDGE_RUNTIME_STATE"
local runtimeState = rawget(_G, RUNTIME_STATE_KEY)
if type(runtimeState) ~= "table" then
    runtimeState = {
        selectionRevision = 0,
        latestSelectionEvent = nil,
        selectionObserversRegistered = false
    }
    rawset(_G, RUNTIME_STATE_KEY, runtimeState)
end
-- Rollback plans are intentionally scoped to one loaded Bridge session. Other
-- runtime fields survive hot reload so selection observers are not duplicated.
runtimeState.rollbackTransactions = {}
runtimeState.transactionRevision = 0

local TRANSACTION_VALIDATION_SENTINEL = {}
local transactionMode = nil
local currentRequestTelemetry = nil

function json.array(values)
    return setmetatable(values or {}, JSON_ARRAY_MT)
end

function json.isArray(value)
    return type(value) == "table" and getmetatable(value) == JSON_ARRAY_MT
end

local function isSequentialArray(value)
    if json.isArray(value) then
        return true
    end
    if type(value) ~= "table" then
        return false
    end

    local count = 0
    local maximum = 0
    for key, _ in pairs(value) do
        if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
            return false
        end
        count = count + 1
        if key > maximum then
            maximum = key
        end
    end
    return count > 0 and maximum == count
end

local ESCAPE_MAP = {
    ["\""] = "\\\"",
    ["\\"] = "\\\\",
    ["\b"] = "\\b",
    ["\f"] = "\\f",
    ["\n"] = "\\n",
    ["\r"] = "\\r",
    ["\t"] = "\\t"
}

local function escapeString(value)
    return value:gsub('[%z\1-\31\\"]', function(character)
        return ESCAPE_MAP[character] or string.format("\\u%04x", string.byte(character))
    end)
end

local function encodeValue(value, stack)
    local valueType = type(value)
    if value == JSON_NULL or valueType == "nil" then
        return "null"
    elseif valueType == "boolean" then
        return value and "true" or "false"
    elseif valueType == "number" then
        if value ~= value or value == math.huge or value == -math.huge then
            error("Cannot encode a non-finite number as JSON")
        end
        return tostring(value)
    elseif valueType == "string" then
        return '"' .. escapeString(value) .. '"'
    elseif valueType ~= "table" then
        error("Cannot encode Lua type " .. valueType .. " as JSON")
    end

    if stack[value] then
        error("Cannot encode cyclic tables as JSON")
    end
    stack[value] = true

    local parts = {}
    if isSequentialArray(value) then
        for index = 1, #value do
            parts[#parts + 1] = encodeValue(value[index], stack)
        end
        stack[value] = nil
        return "[" .. table.concat(parts, ",") .. "]"
    end

    local keys = {}
    for key, _ in pairs(value) do
        if type(key) ~= "string" then
            error("JSON object keys must be strings")
        end
        keys[#keys + 1] = key
    end
    table.sort(keys)

    for _, key in ipairs(keys) do
        local encoded = encodeValue(value[key], stack)
        parts[#parts + 1] = '"' .. escapeString(key) .. '":' .. encoded
    end
    stack[value] = nil
    return "{" .. table.concat(parts, ",") .. "}"
end

function json.encode(value)
    return encodeValue(value, {})
end

local function utf8FromCodepoint(codepoint)
    if codepoint < 0 or codepoint > 0x10FFFF or (codepoint >= 0xD800 and codepoint <= 0xDFFF) then
        error("Invalid Unicode code point in JSON string")
    end
    return utf8.char(codepoint)
end

function json.decode(text)
    if type(text) ~= "string" then
        error("JSON input must be a string")
    end

    local position = 1
    local length = #text

    local function fail(message)
        error(message .. " at byte " .. position)
    end

    local function skipWhitespace()
        while position <= length do
            local byte = string.byte(text, position)
            if byte == 32 or byte == 9 or byte == 10 or byte == 13 then
                position = position + 1
            else
                break
            end
        end
    end

    local parseValue

    local function parseString()
        if text:sub(position, position) ~= '"' then
            fail("Expected string")
        end
        position = position + 1
        local chunks = {}
        local chunkStart = position

        while position <= length do
            local byte = string.byte(text, position)
            if byte == 34 then
                chunks[#chunks + 1] = text:sub(chunkStart, position - 1)
                position = position + 1
                return table.concat(chunks)
            elseif byte == 92 then
                chunks[#chunks + 1] = text:sub(chunkStart, position - 1)
                position = position + 1
                if position > length then
                    fail("Unterminated escape sequence")
                end

                local escape = text:sub(position, position)
                local simple = {
                    ['"'] = '"',
                    ['\\'] = '\\',
                    ['/'] = '/',
                    ['b'] = '\b',
                    ['f'] = '\f',
                    ['n'] = '\n',
                    ['r'] = '\r',
                    ['t'] = '\t'
                }
                if simple[escape] then
                    chunks[#chunks + 1] = simple[escape]
                    position = position + 1
                elseif escape == "u" then
                    local hex = text:sub(position + 1, position + 4)
                    if #hex ~= 4 or not hex:match("^[0-9A-Fa-f]+$") then
                        fail("Invalid Unicode escape")
                    end
                    local codepoint = tonumber(hex, 16)
                    position = position + 5

                    if codepoint >= 0xD800 and codepoint <= 0xDBFF then
                        if text:sub(position, position + 1) ~= "\\u" then
                            fail("High surrogate must be followed by a low surrogate")
                        end
                        local lowHex = text:sub(position + 2, position + 5)
                        if #lowHex ~= 4 or not lowHex:match("^[0-9A-Fa-f]+$") then
                            fail("Invalid low-surrogate escape")
                        end
                        local low = tonumber(lowHex, 16)
                        if low < 0xDC00 or low > 0xDFFF then
                            fail("Invalid low surrogate")
                        end
                        codepoint = 0x10000 + (codepoint - 0xD800) * 0x400 + (low - 0xDC00)
                        position = position + 6
                    end
                    chunks[#chunks + 1] = utf8FromCodepoint(codepoint)
                else
                    fail("Invalid escape sequence")
                end
                chunkStart = position
            elseif byte < 32 then
                fail("Unescaped control character in string")
            else
                position = position + 1
            end
        end
        fail("Unterminated string")
    end

    local function parseNumber()
        local start = position
        if text:sub(position, position) == "-" then
            position = position + 1
        end

        if text:sub(position, position) == "0" then
            position = position + 1
        else
            local digitsStart = position
            while text:sub(position, position):match("%d") do
                position = position + 1
            end
            if position == digitsStart then
                fail("Invalid number")
            end
        end

        if text:sub(position, position) == "." then
            position = position + 1
            local fractionStart = position
            while text:sub(position, position):match("%d") do
                position = position + 1
            end
            if position == fractionStart then
                fail("Invalid number fraction")
            end
        end

        local exponent = text:sub(position, position)
        if exponent == "e" or exponent == "E" then
            position = position + 1
            local sign = text:sub(position, position)
            if sign == "+" or sign == "-" then
                position = position + 1
            end
            local exponentStart = position
            while text:sub(position, position):match("%d") do
                position = position + 1
            end
            if position == exponentStart then
                fail("Invalid number exponent")
            end
        end

        local number = tonumber(text:sub(start, position - 1))
        if number == nil then
            fail("Invalid number")
        end
        return number
    end

    local function parseArray()
        position = position + 1
        skipWhitespace()
        local result = json.array()
        if text:sub(position, position) == "]" then
            position = position + 1
            return result
        end

        while true do
            result[#result + 1] = parseValue()
            skipWhitespace()
            local delimiter = text:sub(position, position)
            if delimiter == "]" then
                position = position + 1
                return result
            elseif delimiter ~= "," then
                fail("Expected ',' or ']' in array")
            end
            position = position + 1
            skipWhitespace()
        end
    end

    local function parseObject()
        position = position + 1
        skipWhitespace()
        local result = {}
        if text:sub(position, position) == "}" then
            position = position + 1
            return result
        end

        while true do
            if text:sub(position, position) ~= '"' then
                fail("Expected object key")
            end
            local key = parseString()
            skipWhitespace()
            if text:sub(position, position) ~= ":" then
                fail("Expected ':' after object key")
            end
            position = position + 1
            skipWhitespace()
            result[key] = parseValue()
            skipWhitespace()
            local delimiter = text:sub(position, position)
            if delimiter == "}" then
                position = position + 1
                return result
            elseif delimiter ~= "," then
                fail("Expected ',' or '}' in object")
            end
            position = position + 1
            skipWhitespace()
        end
    end

    function parseValue()
        skipWhitespace()
        local character = text:sub(position, position)
        if character == '"' then
            return parseString()
        elseif character == "{" then
            return parseObject()
        elseif character == "[" then
            return parseArray()
        elseif character == "-" or character:match("%d") then
            return parseNumber()
        elseif text:sub(position, position + 3) == "true" then
            position = position + 4
            return true
        elseif text:sub(position, position + 4) == "false" then
            position = position + 5
            return false
        elseif text:sub(position, position + 3) == "null" then
            position = position + 4
            return JSON_NULL
        end
        fail("Unexpected token")
    end

    local value = parseValue()
    skipWhitespace()
    if position <= length then
        fail("Trailing data after JSON value")
    end
    return value
end

local function getClientHostInfo()
    local ok, hostInfo = pcall(function()
        return SV:getHostInfo()
    end)
    if ok and type(hostInfo) == "table" then
        return hostInfo
    end
    return {}
end

local HOST_INFO = getClientHostInfo()
local PATH_SEPARATOR = HOST_INFO.osType == "Windows" and "\\" or "/"

local function trimTrailingSeparators(value)
    while #value > 1 and (value:sub(-1) == "/" or value:sub(-1) == "\\") do
        value = value:sub(1, -2)
    end
    return value
end

local function joinPath(directory, fileName)
    return trimTrailingSeparators(directory) .. PATH_SEPARATOR .. fileName
end

local function resolveIpcDirectory()
    local configured = os.getenv("SYNTHV_AGENT_BRIDGE_DIR")
    if configured and configured ~= "" then
        return trimTrailingSeparators(configured)
    end

    if HOST_INFO.osType == "Windows" then
        return trimTrailingSeparators(os.getenv("TEMP") or os.getenv("TMP") or ".")
    end
    return trimTrailingSeparators(os.getenv("TMPDIR") or os.getenv("TMP") or os.getenv("TEMP") or "/tmp")
end

local IPC_DIRECTORY = resolveIpcDirectory()
local PREFIX = joinPath(IPC_DIRECTORY, "synthv-agent-bridge")
local REQUEST_FILE = PREFIX .. ".request.json"
local PROCESSING_FILE = PREFIX .. ".processing.json"
local RESPONSE_FILE = PREFIX .. ".response.json"
local STATUS_FILE = PREFIX .. ".status.json"
local STOP_FILE = PREFIX .. ".stop"
local RELOAD_FILE = PREFIX .. ".reload"
local INSTALL_FILE = PREFIX .. ".install.json"
local SESSION_FILE = PREFIX .. ".session.json"

math.randomseed(os.time() + math.floor(os.clock() * 1000000))
local SESSION_TOKEN = string.format("%d-%d-%06d", os.time(), math.floor(os.clock() * 1000000), math.random(0, 999999))

local function fileExists(filePath)
    local file = io.open(filePath, "rb")
    if file then
        file:close()
        return true
    end
    return false
end

local function readFile(filePath)
    local file, openError = io.open(filePath, "rb")
    if not file then
        return nil, openError
    end
    local content = file:read("*a")
    file:close()
    if #content > MAX_REQUEST_BYTES then
        return nil, "File exceeds the maximum supported request size"
    end
    return content
end

local function removeFile(filePath)
    if fileExists(filePath) then
        os.remove(filePath)
    end
end

local function writeFileAtomically(filePath, content)
    local temporary = string.format("%s.%s.%06d.tmp", filePath, SESSION_TOKEN, math.random(0, 999999))
    local file, openError = io.open(temporary, "wb")
    if not file then
        return false, openError
    end

    local ok, writeError = file:write(content)
    file:flush()
    file:close()
    if not ok then
        removeFile(temporary)
        return false, writeError
    end

    -- Lua's os.rename does not replace an existing destination on Windows.
    removeFile(filePath)
    local renamed, renameError = os.rename(temporary, filePath)
    if not renamed then
        removeFile(temporary)
        return false, renameError
    end
    return true
end

local function writeJsonAtomically(filePath, value)
    local ok, encoded = pcall(json.encode, value)
    if not ok then
        return false, encoded
    end
    return writeFileAtomically(filePath, encoded .. "\n")
end

runtimeState.writeCrashBreadcrumb = function(action, checkpoint)
    writeJsonAtomically(PREFIX .. ".crash-breadcrumb.json", {
        schemaVersion = 1,
        traceId = runtimeState.currentRequestTraceId or "unknown-trace",
        action = action,
        checkpoint = checkpoint,
        executorBuildId = EXECUTOR_BUILD_ID,
        sessionToken = SESSION_TOKEN,
        updatedAtEpochMs = os.time() * 1000
    })
end

local function readJson(filePath)
    local content, readError = readFile(filePath)
    if content == nil then
        return nil, readError
    end
    local ok, value = pcall(json.decode, content)
    if not ok then
        return nil, value
    end
    return value
end

local BRIDGE_ERROR_MT = {}

local function raiseBridgeError(code, message, details)
    error(setmetatable({
        code = code,
        message = message,
        details = details
    }, BRIDGE_ERROR_MT), 0)
end

local function isObject(value)
    return type(value) == "table" and not json.isArray(value)
end

local function isProvided(value)
    return value ~= nil and value ~= JSON_NULL
end

local function requireObject(value, name)
    if not isObject(value) then
        raiseBridgeError("INVALID_ARGUMENT", name .. " must be a JSON object")
    end
    return value
end

local function requireArray(value, name, minimum, maximum)
    if type(value) ~= "table" or not json.isArray(value) then
        raiseBridgeError("INVALID_ARGUMENT", name .. " must be a JSON array")
    end
    if minimum and #value < minimum then
        raiseBridgeError("INVALID_ARGUMENT", name .. " must contain at least " .. minimum .. " item(s)")
    end
    if maximum and #value > maximum then
        raiseBridgeError("INVALID_ARGUMENT", name .. " must contain no more than " .. maximum .. " item(s)")
    end
    return value
end

local function requireString(value, name, allowEmpty)
    if type(value) ~= "string" or (not allowEmpty and value == "") then
        raiseBridgeError("INVALID_ARGUMENT", name .. " must be " .. (allowEmpty and "a string" or "a non-empty string"))
    end
    return value
end

local function requireBoolean(value, name)
    if type(value) ~= "boolean" then
        raiseBridgeError("INVALID_ARGUMENT", name .. " must be a boolean")
    end
    return value
end

local function requireFiniteNumber(value, name, minimum, maximum)
    if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
        raiseBridgeError("INVALID_ARGUMENT", name .. " must be a finite number")
    end
    if minimum and value < minimum then
        raiseBridgeError("INVALID_ARGUMENT", name .. " must be at least " .. minimum)
    end
    if maximum and value > maximum then
        raiseBridgeError("INVALID_ARGUMENT", name .. " must be at most " .. maximum)
    end
    return value
end

local function requireInteger(value, name, minimum, maximum)
    value = requireFiniteNumber(value, name, minimum, maximum)
    if value % 1 ~= 0 then
        raiseBridgeError("INVALID_ARGUMENT", name .. " must be an integer")
    end
    return value
end

local function optionalInteger(value, name, minimum, maximum, defaultValue)
    if not isProvided(value) then
        return defaultValue
    end
    return requireInteger(value, name, minimum, maximum)
end

local function optionalString(value, name, allowEmpty)
    if not isProvided(value) then
        return nil
    end
    return requireString(value, name, allowEmpty)
end

local function optionalNumber(value, name, minimum, maximum)
    if not isProvided(value) then
        return nil
    end
    return requireFiniteNumber(value, name, minimum, maximum)
end

local function optionalBoolean(value, name)
    if not isProvided(value) then
        return nil
    end
    return requireBoolean(value, name)
end

local function responseMode(payload)
    local mode = optionalString(payload.responseMode, "responseMode", false) or "full"
    if mode ~= "full" and mode ~= "compact" then
        raiseBridgeError("INVALID_ARGUMENT", "responseMode must be full or compact")
    end
    return mode
end

local function pageArray(values, offset, limit)
    local page = json.array()
    local totalCount = #values
    local firstIndex = math.min(totalCount + 1, offset + 1)
    local lastIndex = math.min(totalCount, offset + limit)
    for index = firstIndex, lastIndex do
        page[#page + 1] = values[index]
    end
    return page, #page, lastIndex < totalCount
end

local function safeCall(callback, fallback)
    local ok, result = pcall(callback)
    if ok then
        return result
    end
    return fallback
end

local function normalizeDisplayColor(value, name)
    value = requireString(value, name, false)
    local hex = value:gsub("^#", "")
    if not hex:match("^[0-9A-Fa-f]+$") or (#hex ~= 6 and #hex ~= 8) then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            name .. " must use #RRGGBB or AARRGGBB format"
        )
    end
    if #hex == 6 then
        hex = "ff" .. hex
    end
    return hex:lower()
end

local function describeDisplayColor(raw)
    local result = {
        displayColor = raw
    }
    if type(raw) ~= "string" then
        return result
    end

    local hex = raw:gsub("^#", "")
    if not hex:match("^[0-9A-Fa-f]+$") then
        return result
    end
    if #hex == 6 then
        result.displayColorArgb = ("ff" .. hex):lower()
        result.displayColorRgb = ("#" .. hex):lower()
    elseif #hex == 8 then
        result.displayColorArgb = hex:lower()
        result.displayColorRgb = ("#" .. hex:sub(3)):lower()
    end
    return result
end

local function setDisplayColorVerified(track, color, path)
    local writeOk, writeError = pcall(function()
        track:setDisplayColor(color)
    end)
    if not writeOk then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            "This SynthV Lua host rejected the track display color",
            {
                capability = "Track.setDisplayColor",
                field = path,
                requestedArgb = color,
                cause = tostring(writeError)
            }
        )
    end

    local raw = safeCall(function()
        return track:getDisplayColor()
    end, "")
    local observed = describeDisplayColor(raw)
    if observed.displayColorArgb ~= color then
        raiseBridgeError(
            "HOST_POSTCONDITION_FAILED",
            "SynthV did not retain the requested track display color",
            {
                field = path,
                requestedArgb = color,
                actualRaw = raw,
                actualArgb = observed.displayColorArgb or JSON_NULL
            }
        )
    end

end

local function copyHostInfo()
    local result = {}
    local fields = {
        "osType",
        "osName",
        "hostName",
        "hostVersion",
        "hostVersionNumber",
        "languageCode"
    }
    for _, field in ipairs(fields) do
        if HOST_INFO[field] ~= nil then
            result[field] = HOST_INFO[field]
        end
    end
    return result
end

local function currentProjectFile()
    return safeCall(function()
        return SV:getProject():getFileName() or ""
    end, "")
end

local function writeStatus(state, message)
    local status = {
        protocolVersion = PROTOCOL_VERSION,
        protocolVersions = json.array({
            PROTOCOL_VERSION
        }),
        preferredProtocolVersion = PROTOCOL_VERSION,
        state = state,
        updatedAtEpochMs = os.time() * 1000,
        bridgeVersion = BRIDGE_VERSION,
        executorBuildId = EXECUTOR_BUILD_ID,
        host = copyHostInfo(),
        projectFile = currentProjectFile(),
        ipcDirectory = IPC_DIRECTORY,
        sessionToken = SESSION_TOKEN
    }
    if message then
        status.message = message
    end
    local ok, statusError = writeJsonAtomically(STATUS_FILE, status)
    if not ok then
        return false, statusError
    end
    return true
end

local function writeSessionFile()
    return writeJsonAtomically(SESSION_FILE, {
        token = SESSION_TOKEN,
        startedAtEpochMs = os.time() * 1000,
        bridgeVersion = BRIDGE_VERSION,
        executorBuildId = EXECUTOR_BUILD_ID
    })
end

local function ownsSession()
    local session = readJson(SESSION_FILE)
    return isObject(session) and session.token == SESSION_TOKEN
end

local function isoTimestamp()
    return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

local function normalizeError(errorValue)
    if type(errorValue) == "table" and getmetatable(errorValue) == BRIDGE_ERROR_MT then
        return errorValue
    end

    local message = tostring(errorValue)
    local details = nil
    if debug and debug.traceback then
        details = { traceback = debug.traceback(message, 2) }
    end
    return {
        code = "INTERNAL_ERROR",
        message = message,
        details = details
    }
end

local function raiseUndoRequiredExecutionError(action, errorValue)
    local normalized = normalizeError(errorValue)
    local details = {}
    if type(normalized.details) == "table" and normalized.details ~= JSON_NULL then
        for key, value in pairs(normalized.details) do
            details[key] = value
        end
    end
    details.action = action
    details.partialWritePossible = true
    details.undoRequired = true
    details.undoGuidance =
        "Use SynthV Edit > Undo once before any retry, then reread the target."
    raiseBridgeError(
        normalized.code or "PROJECT_WRITE_EXECUTION_FAILED",
        normalized.message or "SynthV rejected a prevalidated project write during execution",
        details
    )
end

function raiseUndoRequiredPostconditionError(action, message, details)
    details = details or {}
    details.action = action
    details.partialWritePossible = true
    details.undoRequired = true
    details.undoGuidance =
        "Use SynthV Edit > Undo once before any retry, then reread the target."
    raiseBridgeError("HOST_POSTCONDITION_FAILED", message, details)
end

local function telemetryNowMs()
    return os.clock() * 1000
end

local function roundedMilliseconds(value)
    return math.floor(math.max(0, value) * 100 + 0.5) / 100
end

local function beginRequestTelemetry()
    local now = telemetryNowMs()
    currentRequestTelemetry = {
        startedAtMs = now,
        previousAtMs = now,
        stages = json.array(),
        seen = {}
    }
end

local function recordLuaStage(stage)
    local telemetry = currentRequestTelemetry
    if telemetry == nil or telemetry.seen[stage] or #telemetry.stages >= 24 then
        return
    end
    local now = telemetryNowMs()
    telemetry.stages[#telemetry.stages + 1] = {
        stage = stage,
        durationMs = roundedMilliseconds(now - telemetry.previousAtMs)
    }
    telemetry.previousAtMs = now
    telemetry.seen[stage] = true
end

local function finishRequestTelemetry()
    local telemetry = currentRequestTelemetry
    if telemetry == nil then
        return nil
    end
    recordLuaStage("projected")
    return {
        totalMs = roundedMilliseconds(
            telemetryNowMs() - telemetry.startedAtMs
        ),
        stages = telemetry.stages
    }
end

local function writeResponse(requestId, traceId, ok, value, telemetry)
    local response = {
        v = PROTOCOL_VERSION,
        id = requestId,
        t = traceId,
        b = EXECUTOR_BUILD_ID
    }
    if telemetry ~= nil then
        response.m = telemetry
    end
    if ok then
        response.r = value == nil and JSON_NULL or value
    else
        response.e = {
            code = value.code or "INTERNAL_ERROR",
            message = value.message or "Unknown bridge error"
        }
        if value.details ~= nil then
            response.e.details = value.details
        end
    end

    local wrote, writeError = writeJsonAtomically(RESPONSE_FILE, response)
    if not wrote then
        writeStatus("error", "Unable to write response: " .. tostring(writeError))
    end
end

local function getProject()
    local project = SV:getProject()
    if not project then
        raiseBridgeError("PROJECT_UNAVAILABLE", "No Synthesizer V project is open")
    end
    return project
end

local function createUndoRecord(project)
    if transactionMode == "validate" then
        error(TRANSACTION_VALIDATION_SENTINEL, 0)
    end
    if transactionMode == "execute" then
        return
    end
    recordLuaStage("preflighted")
    project:newUndoRecord()
    recordLuaStage("undoOpened")
end

local function executeCommandPipeline(specification)
    local state = specification.freshRead()
    recordLuaStage("freshRead")

    if specification.guard ~= nil then
        specification.guard(state)
    end
    recordLuaStage("guarded")

    local plan = specification.preflight(state)
    if type(plan) ~= "table"
        or type(plan.changedCount) ~= "number"
        or plan.changedCount < 0
        or plan.changedCount ~= math.floor(plan.changedCount) then
        raiseBridgeError(
            "INTERNAL_ERROR",
            "The command adapter produced an invalid effect plan",
            { action = specification.action }
        )
    end
    if specification.requireSerializablePlan then
        local planSerializable = pcall(function()
            json.encode(plan)
        end)
        if not planSerializable then
            raiseBridgeError(
                "INTERNAL_ERROR",
                "The command adapter produced a non-serializable effect plan",
                { action = specification.action }
            )
        end
    end
    recordLuaStage("preflighted")
    recordLuaStage("effectPlanned")

    if plan.changedCount == 0 then
        local result = specification.alreadySatisfied(state, plan)
        recordLuaStage("verified")
        return result
    end

    createUndoRecord(state.project)
    local mutationOk, mutationError = pcall(
        specification.mutate,
        state,
        plan
    )
    if not mutationOk then
        raiseUndoRequiredExecutionError(specification.action, mutationError)
    end
    recordLuaStage("mutated")

    local verificationOk, resultOrError = pcall(
        specification.verify,
        state,
        plan
    )
    if not verificationOk then
        raiseUndoRequiredExecutionError(specification.action, resultOrError)
    end
    recordLuaStage("verified")
    return resultOrError
end

local function resolveTrack(payload)
    local project = getProject()
    local trackIndex = requireInteger(payload.trackIndex, "trackIndex", 1, project:getNumTracks())
    local track = project:getTrack(trackIndex)
    if not track then
        raiseBridgeError("TRACK_NOT_FOUND", "Track does not exist", { trackIndex = trackIndex })
    end
    return project, track, trackIndex
end

local function resolveReference(payload)
    local project, track, trackIndex = resolveTrack(payload)
    local groupIndex = optionalInteger(payload.groupIndex, "groupIndex", 1, track:getNumGroups(), 1)
    local reference = track:getGroupReference(groupIndex)
    if not reference then
        raiseBridgeError("GROUP_NOT_FOUND", "Group reference does not exist", {
            trackIndex = trackIndex,
            groupIndex = groupIndex
        })
    end

    local instrumental = reference:isInstrumental()
    local group = instrumental and nil or reference:getTarget()

    local expectedUuid = optionalString(payload.groupUuid, "groupUuid", false)
    if expectedUuid then
        local actualUuid = group and group:getUUID() or nil
        if expectedUuid ~= actualUuid then
            raiseBridgeError("STALE_GROUP", "groupUuid no longer matches the target group", {
                expected = expectedUuid,
                actual = actualUuid or JSON_NULL,
                trackIndex = trackIndex,
                groupIndex = groupIndex
            })
        end
    end

    return project, track, trackIndex, reference, group, groupIndex
end

local function resolveGroup(payload)
    local project, track, trackIndex, reference, group, groupIndex = resolveReference(payload)
    if reference:isInstrumental() then
        raiseBridgeError("INSTRUMENTAL_GROUP", "The selected group is an instrumental audio group")
    end
    if not group then
        raiseBridgeError("GROUP_NOT_FOUND", "The selected group has no note-group target")
    end
    return project, track, trackIndex, reference, group, groupIndex
end

local function serializeMixer(track)
    local mixer = track:getMixer()
    return {
        gainDecibel = mixer:getGainDecibel(),
        pan = mixer:getPan(),
        muted = mixer:isMuted(),
        solo = mixer:isSolo()
    }
end

local function sanitizeForJson(value, seen)
    if value == nil then
        return JSON_NULL
    end

    local valueType = type(value)
    if valueType == "number" then
        if value ~= value or value == math.huge or value == -math.huge then
            return JSON_NULL
        end
        return value
    elseif valueType == "string" or valueType == "boolean" then
        return value
    elseif valueType ~= "table" then
        return tostring(value)
    end

    seen = seen or {}
    if seen[value] then
        return "<cycle>"
    end
    seen[value] = true

    local result
    if isSequentialArray(value) then
        result = json.array()
        for index = 1, #value do
            result[index] = sanitizeForJson(value[index], seen)
        end
    else
        result = {}
        for key, child in pairs(value) do
            if type(key) == "string" then
                result[key] = sanitizeForJson(child, seen)
            end
        end
    end

    seen[value] = nil
    return result
end

local function makeNoteFingerprint(groupUuid, noteIndex, note, encodedAttributes)
    local lyrics = note:getLyrics() or ""
    local phonemes = note:getPhonemes() or ""
    local attributes = encodedAttributes
        or json.encode(sanitizeForJson(note:getAttributes()))
    local languageOverride = safeCall(function()
        return note:getLanguageOverride()
    end, "") or ""
    local musicalType = safeCall(function()
        return note:getMusicalType()
    end, "") or ""
    local pitchAutoMode = safeCall(function()
        return note:getPitchAutoMode()
    end, nil)
    local rapAccent = safeCall(function()
        return note:getRapAccent()
    end, "") or ""
    local retakeCount = safeCall(function()
        return note:getRetakes():getNumTakes()
    end, 0) or 0
    local parts = {
        groupUuid,
        tostring(noteIndex),
        tostring(note:getOnset()),
        tostring(note:getDuration()),
        tostring(note:getPitch()),
        tostring(note:getDetune()),
        tostring(#lyrics) .. ":" .. lyrics,
        tostring(#phonemes) .. ":" .. phonemes,
        tostring(#languageOverride) .. ":" .. languageOverride,
        tostring(#musicalType) .. ":" .. musicalType,
        tostring(pitchAutoMode),
        tostring(#rapAccent) .. ":" .. rapAccent,
        tostring(retakeCount),
        tostring(#attributes) .. ":" .. attributes
    }
    return table.concat(parts, "|")
end

runtimeState.makeNoteContentFingerprint = function(groupUuid, note)
    -- A note index is a locator, not note-owned content. Use a fixed index for
    -- before/after and whole-Group multisets so onset changes that reorder
    -- notes can still be verified without mistaking the reordering for data
    -- loss.
    return makeNoteFingerprint(groupUuid, 0, note)
end

runtimeState.snapshotNoteContent = function(group)
    local groupUuid = group:getUUID()
    local snapshot = {}
    for noteIndex = 1, group:getNumNotes() do
        snapshot[#snapshot + 1] =
            runtimeState.makeNoteContentFingerprint(
                groupUuid,
                group:getNote(noteIndex)
            )
    end
    table.sort(snapshot)
    return snapshot
end

runtimeState.snapshotNoteContentInOrder = function(group)
    local groupUuid = group:getUUID()
    local snapshot = {}
    for noteIndex = 1, group:getNumNotes() do
        snapshot[#snapshot + 1] =
            runtimeState.makeNoteContentFingerprint(
                groupUuid,
                group:getNote(noteIndex)
            )
    end
    return snapshot
end

runtimeState.noteContentSnapshotsEqual = function(left, right)
    if #left ~= #right then return false end
    for index = 1, #left do
        if left[index] ~= right[index] then return false end
    end
    return true
end

local function serializeNote(group, reference, note, noteIndex)
    local groupUuid = group:getUUID()
    local sanitizedAttributes = sanitizeForJson(note:getAttributes())
    local encodedAttributes = json.encode(sanitizedAttributes)
    local localOnset = note:getOnset()
    local localEnd = note:getEnd()
    local localPitch = note:getPitch()
    local absoluteOnset = localOnset + reference:getTimeOffset()
    local absoluteEnd = localEnd + reference:getTimeOffset()
    local absolutePitch = localPitch + reference:getPitchOffset()
    local timeAxis = getProject():getTimeAxis()
    local absoluteOnsetSeconds = timeAxis:getSecondsFromBlick(absoluteOnset)
    local absoluteEndSeconds = timeAxis:getSecondsFromBlick(absoluteEnd)

    local result = {
        noteIndex = noteIndex,
        fingerprint = makeNoteFingerprint(
            groupUuid,
            noteIndex,
            note,
            encodedAttributes
        ),
        onset = localOnset,
        duration = note:getDuration(),
        endPosition = localEnd,
        pitch = localPitch,
        lyrics = note:getLyrics(),
        phonemes = note:getPhonemes(),
        detune = note:getDetune(),
        attributes = sanitizedAttributes,
        absoluteOnset = absoluteOnset,
        absoluteEnd = absoluteEnd,
        absolutePitch = absolutePitch,
        onsetQuarters = SV:blick2Quarter(localOnset),
        durationQuarters = SV:blick2Quarter(note:getDuration()),
        absoluteOnsetSeconds = absoluteOnsetSeconds,
        absoluteEndSeconds = absoluteEndSeconds,
        absoluteDurationSeconds = absoluteEndSeconds - absoluteOnsetSeconds
    }

    local languageOverride = safeCall(function()
        return note:getLanguageOverride()
    end, nil)
    if languageOverride ~= nil then
        result.languageOverride = languageOverride
    end

    local musicalType = safeCall(function()
        return note:getMusicalType()
    end, nil)
    if musicalType ~= nil then
        result.musicalType = musicalType
    end

    local pitchAutoMode = safeCall(function()
        return note:getPitchAutoMode()
    end, nil)
    if pitchAutoMode ~= nil then
        result.pitchAutoMode = pitchAutoMode
    end

    local rapAccent = safeCall(function()
        return note:getRapAccent()
    end, nil)
    if rapAccent ~= nil then
        result.rapAccent = rapAccent
    end

    local retakeCount = safeCall(function()
        return note:getRetakes():getNumTakes()
    end, nil)
    if retakeCount ~= nil then
        result.retakeCount = retakeCount
    end

    return result
end

local function countTrackNotes(track)
    local count = 0
    for groupIndex = 1, track:getNumGroups() do
        local reference = track:getGroupReference(groupIndex)
        if reference and not reference:isInstrumental() then
            local group = reference:getTarget()
            if group then
                count = count + group:getNumNotes()
            end
        end
    end
    return count
end

local function getMainGroupUuid(track)
    local reference = track:getGroupReference(1)
    if reference and not reference:isInstrumental() then
        local group = reference:getTarget()
        if group then
            return group:getUUID()
        end
    end
    return nil
end

local function makeTrackFingerprint(track)
    local mainGroupUuid = getMainGroupUuid(track)
    if mainGroupUuid then
        return "main-group:" .. mainGroupUuid
    end
    return table.concat({
        "fallback",
        track:getName() or "",
        tostring(track:getNumGroups()),
        tostring(track:getDuration())
    }, "|")
end

local function summarizeFingerprint(value)
    if type(value) ~= "string" then
        return {
            kind = type(value),
            length = 0
        }
    end
    local hash = 2166136261
    for index = 1, #value do
        hash = ((hash ~ value:byte(index)) * 16777619) & 0xffffffff
    end
    return {
        digest = string.format("fnv1a32:%08x", hash),
        length = #value
    }
end

local function fingerprintMismatchDetails(expected, actual)
    return {
        changed = true,
        expectedSummary = summarizeFingerprint(expected),
        actualSummary = summarizeFingerprint(actual)
    }
end

local function validateTrackFingerprint(track, expectedFingerprint, trackIndex)
    if not expectedFingerprint then
        return
    end
    local actual = makeTrackFingerprint(track)
    if actual ~= expectedFingerprint then
        local details = fingerprintMismatchDetails(expectedFingerprint, actual)
        details.trackIndex = trackIndex
        raiseBridgeError(
            "STALE_TRACK",
            "trackFingerprint no longer matches trackIndex",
            details
        )
    end
end

local function serializeMainGroupLocator(track, trackIndex)
    local reference = track:getGroupReference(1)
    if not reference or reference:isInstrumental() or not reference:getTarget() then
        return JSON_NULL
    end
    return {
        trackIndex = trackIndex,
        groupIndex = 1,
        groupUuid = reference:getTarget():getUUID()
    }
end

local function makeReferenceFingerprint(reference)
    local instrumental = reference:isInstrumental()
    local targetUuid = nil
    if not instrumental then
        local target = reference:getTarget()
        targetUuid = target and target:getUUID() or ""
    end
    return table.concat({
        instrumental and "instrumental" or "vocal",
        targetUuid or "",
        tostring(safeCall(function()
            return reference:isMain()
        end, false)),
        tostring(safeCall(function()
            return reference:isMuted()
        end, false)),
        tostring(safeCall(function()
            return reference:getTimeOffset()
        end, 0)),
        tostring(safeCall(function()
            return reference:getPitchOffset()
        end, 0)),
        tostring(safeCall(function()
            return reference:getOnset()
        end, 0)),
        tostring(safeCall(function()
            return reference:getDuration()
        end, 0)),
        json.encode(sanitizeForJson(safeCall(function()
            return reference:getVoice()
        end, {})))
    }, "|")
end

local function serializePitchControl(group, control, controlIndex)
    local position = control:getPosition()
    local pitch = control:getPitch()
    local pointsOk, rawPoints = pcall(function()
        return control:getPoints()
    end)
    local result = {
        pitchControlIndex = controlIndex,
        kind = pointsOk and "curve" or "point",
        position = position,
        pitch = pitch
    }
    if pointsOk then
        local points = json.array()
        for index = 1, #rawPoints do
            points[#points + 1] = {
                offset = rawPoints[index][1],
                value = rawPoints[index][2]
            }
        end
        result.points = points
    end
    result.fingerprint = table.concat({
        group:getUUID(),
        tostring(controlIndex),
        result.kind,
        tostring(position),
        tostring(pitch),
        result.points and json.encode(result.points) or ""
    }, "|")
    return result
end

local function serializePitchControls(group)
    local controls = json.array()
    local count = safeCall(function()
        return group:getNumPitchControls()
    end, 0)
    for controlIndex = 1, count do
        controls[#controls + 1] =
            serializePitchControl(group, group:getPitchControl(controlIndex), controlIndex)
    end
    return controls
end

local function makeLibraryGroupFingerprint(group)
    local noteFingerprints = json.array()
    for noteIndex = 1, group:getNumNotes() do
        noteFingerprints[#noteFingerprints + 1] =
            makeNoteFingerprint(group:getUUID(), noteIndex, group:getNote(noteIndex))
    end
    return json.encode({
        groupUuid = group:getUUID(),
        name = group:getName(),
        notes = noteFingerprints,
        pitchControls = serializePitchControls(group)
    })
end

local function countGroupReferences(project, group)
    local count = 0
    local groupUuid = group:getUUID()
    for trackIndex = 1, project:getNumTracks() do
        local track = project:getTrack(trackIndex)
        for groupIndex = 1, track:getNumGroups() do
            local reference = track:getGroupReference(groupIndex)
            if reference and not reference:isInstrumental() then
                local target = reference:getTarget()
                if target and target:getUUID() == groupUuid then
                    count = count + 1
                end
            end
        end
    end
    return count
end

local GROUP_CONTENT_WRITE_ACTIONS = {
    activate_note_retake = true,
    add_notes = true,
    add_pitch_controls = true,
    apply_expression_preset = true,
    apply_group_tuning = true,
    clear_automation = true,
    delete_note_retake = true,
    delete_notes = true,
    delete_pitch_controls = true,
    edit_notes = true,
    edit_pitch_controls = true,
    fit_lyrics = true,
    generate_note_retake = true,
    humanize_notes = true,
    set_automation_points = true,
    set_note_phoneme_properties = true,
    simplify_automation = true,
    transform_notes = true
}

local function actionMutatesGroupContent(action, payload, reference)
    if GROUP_CONTENT_WRITE_ACTIONS[action] then
        if action == "add_notes"
            and payload.grouping == "ensureNonMain"
            and reference:isMain() then
            return false
        end
        if action == "apply_group_tuning" then
            return isProvided(payload.noteEdits)
                or isProvided(payload.automations)
                or isProvided(payload.pitchControls)
        end
        return true
    end
    if action == "update_group" then
        return isProvided(payload.name) or isProvided(payload.scale)
    end
    if action == "script_data" then
        if payload.operation ~= "set" and payload.operation ~= "remove" then
            return false
        end
        return payload.objectType == "group"
            or payload.objectType == "note"
            or payload.objectType == "retakes"
            or payload.objectType == "automation"
            or payload.objectType == "pitchControl"
    end
    return false
end

local function validateSharedGroupWriteSafety(action, payload)
    if not GROUP_CONTENT_WRITE_ACTIONS[action]
        and action ~= "update_group"
        and action ~= "script_data" then
        return
    end
    if action == "update_group"
        and not isProvided(payload.name)
        and not isProvided(payload.scale) then
        return
    end
    if action == "script_data"
        and (payload.operation ~= "set" and payload.operation ~= "remove"
            or (payload.objectType ~= "group"
                and payload.objectType ~= "note"
                and payload.objectType ~= "retakes"
                and payload.objectType ~= "automation"
                and payload.objectType ~= "pitchControl")) then
        return
    end

    local project, _track, trackIndex, reference, group, groupIndex =
        resolveGroup(payload)
    if not actionMutatesGroupContent(action, payload, reference) then
        return
    end

    local policy =
        optionalString(payload.sharedGroupPolicy, "sharedGroupPolicy", false)
            or "reject"
    if policy ~= "reject" and policy ~= "allowAllReferences" then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "sharedGroupPolicy must be reject or allowAllReferences",
            { sharedGroupPolicy = policy }
        )
    end

    local referenceCount = countGroupReferences(project, group)
    local expectedReferenceCount = optionalInteger(
        payload.expectedReferenceCount,
        "expectedReferenceCount",
        1
    )
    if expectedReferenceCount ~= nil and expectedReferenceCount ~= referenceCount then
        raiseBridgeError(
            "STALE_GROUP_REFERENCE_COUNT",
            "The Note Group reference count changed after it was read",
            {
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                expectedReferenceCount = expectedReferenceCount,
                actualReferenceCount = referenceCount
            }
        )
    end

    if referenceCount <= 1 then
        return
    end
    if policy ~= "allowAllReferences" then
        raiseBridgeError(
            "SHARED_GROUP_WRITE",
            "This Note Group is referenced more than once; the requested content edit would affect every reference",
            {
                action = action,
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                referenceCount = referenceCount,
                requiredPolicy = "allowAllReferences",
                requiredExpectedReferenceCount = referenceCount
            }
        )
    end
    if expectedReferenceCount == nil then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "expectedReferenceCount is required when sharedGroupPolicy=allowAllReferences",
            {
                groupUuid = group:getUUID(),
                referenceCount = referenceCount
            }
        )
    end
end

-- Adapters for SynthV 2.3.0 runtime behavior that the official index generated
-- 2025-10-09 does not document. Grouped in one table to respect Lua's
-- 200-local limit for the main chunk.
local HOST_2_3 = { versionNumber = 131840 }

-- Per-note language identifiers used by SynthV's 2.3.0 phoneme reference and
-- voice catalog. Note:setLanguageOverride stores any string without
-- validation, so this table is the only guard against persisting an unknown
-- language. Values are the minimum hostVersionNumber that synthesizes it.
HOST_2_3.noteLanguageOverrides = {
    [""] = 0,
    mandarin = 0,
    japanese = 0,
    english = 0,
    cantonese = 0,
    korean = 0,
    spanish = 0,
    french = HOST_2_3.versionNumber,
    german = HOST_2_3.versionNumber,
    italian = HOST_2_3.versionNumber,
    portuguese = HOST_2_3.versionNumber
}

function HOST_2_3.requireNoteLanguageOverride(value, path)
    local language = requireString(value, path, true)
    local minimumHostVersion = HOST_2_3.noteLanguageOverrides[language]
    if minimumHostVersion == nil then
        raiseBridgeError("INVALID_ARGUMENT", path .. " is unsupported")
    end
    local hostVersion = tonumber(HOST_INFO.hostVersionNumber) or 0
    if hostVersion < minimumHostVersion then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            path .. " requires a newer SynthV host",
            {
                capability = "Note.languageOverride",
                language = language,
                minimumHostVersionNumber = minimumHostVersion,
                hostVersionNumber = hostVersion
            }
        )
    end
    return language
end

-- SynthV 2.3.0 reports the documented phonesetOverride Note attribute as
-- phoneset. Read either key and write back the key the host reports.
function HOST_2_3.phonesetAttributeKey(attributes)
    if type(attributes) == "table" and attributes.phoneset ~= nil then
        return "phoneset"
    end
    return "phonesetOverride"
end

function HOST_2_3.phonesetValue(attributes)
    if type(attributes) ~= "table" then
        return nil
    end
    return attributes[HOST_2_3.phonesetAttributeKey(attributes)]
end

-- NoteGroup:getScale()/setScale({root, type}) exist from 2.3.0. Older hosts
-- omit scale.
function HOST_2_3.readGroupScale(group)
    local scale = safeCall(function()
        if group.getScale == nil then
            return nil
        end
        return group:getScale()
    end, nil)
    if type(scale) ~= "table"
        or type(scale.root) ~= "string"
        or type(scale.type) ~= "string" then
        return nil
    end
    return { root = scale.root, type = scale.type }
end

function HOST_2_3.listContains(list, value)
    if type(list) ~= "table" then
        return false
    end
    for index = 1, #list do
        if list[index] == value then
            return true
        end
    end
    return false
end

-- NoteGroup:setScale silently ignores unknown roots/types and can apply only
-- the root, so validate against the host's own SV:scaleNotes()/scaleTypes().
function HOST_2_3.prepareGroupScale(value, group)
    local input = requireObject(value, "scale")
    for key, _item in pairs(input) do
        if key ~= "root" and key ~= "type" then
            raiseBridgeError("INVALID_ARGUMENT", "scale contains an unsupported field", {
                field = key
            })
        end
    end
    local root = requireString(input.root, "scale.root", false)
    local scaleType = requireString(input.type, "scale.type", false)
    local supported = group ~= nil and safeCall(function()
        return group.getScale ~= nil
            and group.setScale ~= nil
            and SV.scaleNotes ~= nil
            and SV.scaleTypes ~= nil
    end, false)
    if not supported then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            "This SynthV host cannot change a Note Group scale",
            { capability = "NoteGroup.setScale" }
        )
    end
    local roots = safeCall(function()
        return SV:scaleNotes()
    end, nil)
    local scaleTypes = safeCall(function()
        return SV:scaleTypes()
    end, nil)
    if not HOST_2_3.listContains(roots, root) then
        raiseBridgeError("INVALID_ARGUMENT", "scale.root is not one of SV:scaleNotes()", {
            allowed = type(roots) == "table" and roots or JSON_NULL
        })
    end
    if not HOST_2_3.listContains(scaleTypes, scaleType) then
        raiseBridgeError("INVALID_ARGUMENT", "scale.type is not one of SV:scaleTypes()", {
            allowed = type(scaleTypes) == "table" and scaleTypes or JSON_NULL
        })
    end
    return { root = root, type = scaleType }
end

-- Automation:setInterpolationMethod exists from 2.3.0. The host stores
-- lowercase names and silently turns unknown names into "linear", so only
-- these verified names are accepted.
HOST_2_3.interpolationMethods = {
    linear = true,
    cosine = true,
    cubic = true
}

function HOST_2_3.prepareAutomationInterpolation(automation, value)
    if not isProvided(value) then
        return nil
    end
    local method = requireString(value, "interpolationMethod", false)
    if not HOST_2_3.interpolationMethods[method] then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "interpolationMethod must be linear, cosine, or cubic"
        )
    end
    local supported = safeCall(function()
        return automation.setInterpolationMethod ~= nil
    end, false)
    if not supported then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            "This SynthV host cannot change Automation interpolation",
            { capability = "Automation.setInterpolationMethod" }
        )
    end
    return method
end

function HOST_2_3.interpolationMatches(actual, method)
    return type(actual) == "string" and actual:lower() == method
end

local function serializeLibraryGroup(project, group, libraryIndex)
    return {
        libraryIndex = libraryIndex,
        groupUuid = group:getUUID(),
        fingerprint = makeLibraryGroupFingerprint(group),
        name = group:getName(),
        scale = HOST_2_3.readGroupScale(group),
        noteCount = group:getNumNotes(),
        pitchControlCount = safeCall(function()
            return group:getNumPitchControls()
        end, 0),
        referenceCount = countGroupReferences(project, group)
    }
end

local function serializeTrackSummary(track, trackIndex)
    local rawDisplayColor = safeCall(function()
        return track:getDisplayColor()
    end, "")
    local color = describeDisplayColor(rawDisplayColor)
    local result = {
        trackIndex = trackIndex,
        fingerprint = makeTrackFingerprint(track),
        mainGroupUuid = getMainGroupUuid(track),
        name = track:getName(),
        displayColor = color.displayColor,
        displayOrder = safeCall(function()
            return track:getDisplayOrder()
        end, trackIndex),
        duration = track:getDuration(),
        groupCount = track:getNumGroups(),
        noteCount = countTrackNotes(track),
        bounced = safeCall(function()
            return track:isBounced()
        end, false),
        mixer = serializeMixer(track)
    }
    if color.displayColorArgb then
        result.displayColorArgb = color.displayColorArgb
    end
    if color.displayColorRgb then
        result.displayColorRgb = color.displayColorRgb
    end
    return result
end

local function serializeGroup(reference, groupIndex, offset, limit)
    local result = {
        groupIndex = groupIndex,
        referenceFingerprint = makeReferenceFingerprint(reference),
        instrumental = reference:isInstrumental(),
        main = reference:isMain(),
        muted = safeCall(function()
            return reference:isMuted()
        end, false),
        timeOffset = safeCall(function()
            return reference:getTimeOffset()
        end, 0),
        pitchOffset = safeCall(function()
            return reference:getPitchOffset()
        end, 0),
        onset = safeCall(function()
            return reference:getOnset()
        end, 0),
        duration = safeCall(function()
            return reference:getDuration()
        end, 0),
        endPosition = safeCall(function()
            return reference:getEnd()
        end, 0)
    }

    if result.instrumental then
        result.noteCount = 0
        result.notes = json.array()
        result.returnedNoteOffset = 0
        result.returnedNoteCount = 0
        result.hasMore = false
        return result
    end

    local group = reference:getTarget()
    if not group then
        raiseBridgeError("GROUP_NOT_FOUND", "A vocal group reference has no target", {
            groupIndex = groupIndex
        })
    end

    local noteCount = group:getNumNotes()
    local startIndex = math.min(noteCount + 1, offset + 1)
    local endIndex = math.min(noteCount, offset + limit)
    local notes = json.array()
    for noteIndex = startIndex, endIndex do
        notes[#notes + 1] = serializeNote(group, reference, group:getNote(noteIndex), noteIndex)
    end

    result.groupUuid = group:getUUID()
    result.name = group:getName()
    result.scale = HOST_2_3.readGroupScale(group)
    result.noteCount = noteCount
    result.pitchControlCount = safeCall(function()
        return group:getNumPitchControls()
    end, 0)
    result.voice = safeCall(function()
        return reference:getVoice()
    end, {})
    result.returnedNoteOffset = offset
    result.returnedNoteCount = #notes
    result.hasMore = endIndex < noteCount
    result.notes = notes
    return result
end

local GROUP_VOICE_PARAMETERS = {
    loudness = { hostKey = "paramLoudness", minimum = -48, maximum = 12 },
    tension = { hostKey = "paramTension", minimum = -1, maximum = 1 },
    breathiness = { hostKey = "paramBreathiness", minimum = -1, maximum = 1 },
    gender = { hostKey = "paramGender", minimum = -1, maximum = 1 },
    toneShift = { hostKey = "paramToneShift", minimum = -1, maximum = 1 }
}

local function valueOrNull(value)
    if value == nil then
        return JSON_NULL
    end
    return value
end

local function inspectPhonemeCapabilities(_group)
    return {
        strengthRetained = JSON_NULL,
        reason = "not_probed_write_verified",
        probed = false,
        ranges = {
            leftOffset = {
                minimum = JSON_NULL,
                maximum = JSON_NULL,
                unit = "seconds"
            },
            position = { minimum = 0, maximum = 1 },
            activity = { minimum = 0, maximum = 1 },
            strength = { minimum = -1, maximum = 1 }
        }
    }
end

local function serializeGroupVoice(reference, trackIndex, groupIndex)
    if reference:isInstrumental() then
        raiseBridgeError("INVALID_ARGUMENT", "Instrumental references do not expose vocal voice properties")
    end
    local group = reference:getTarget()
    if not group then
        raiseBridgeError("GROUP_NOT_FOUND", "A vocal group reference has no target", {
            trackIndex = trackIndex,
            groupIndex = groupIndex
        })
    end

    local rawVoice = safeCall(function()
        return reference:getVoice()
    end, {})
    if type(rawVoice) ~= "table" then
        rawVoice = {}
    end

    local parameters = {}
    for publicName, definition in pairs(GROUP_VOICE_PARAMETERS) do
        parameters[publicName] = valueOrNull(rawVoice[definition.hostKey])
    end

    local rawVocalModes = rawVoice.vocalModeParams
    local vocalModes = {}
    if type(rawVocalModes) == "table" then
        vocalModes = sanitizeForJson(rawVocalModes)
    end

    local singersPresent = type(rawVoice.singers) == "number"
    local spacingPresent = type(rawVoice.spacing) == "number"
    return {
        trackIndex = trackIndex,
        groupIndex = groupIndex,
        groupUuid = group:getUUID(),
        referenceFingerprint = makeReferenceFingerprint(reference),
        singerIdentity = {
            readable = false,
            assignable = false,
            parameterUpdatesSupported = true,
            reason =
                "SynthV's scripting API exposes NoteGroupReference:getVoice/setVoice properties but no singer or voice database identity selector"
        },
        parameters = parameters,
        vocalModes = vocalModes,
        experimentalUnison = {
            documented = false,
            singersFieldPresent = singersPresent,
            spacingFieldPresent = spacingPresent,
            singers = singersPresent and rawVoice.singers or JSON_NULL,
            spacing = spacingPresent and rawVoice.spacing or JSON_NULL
        },
        phonemeCapabilities = inspectPhonemeCapabilities(group),
        rawVoice = sanitizeForJson(rawVoice)
    }
end

local function numbersMatch(left, right)
    return type(left) == "number"
        and type(right) == "number"
        and math.abs(left - right) <= 0.000001
end

local function jsonValuesMatch(expected, actual, path, allowAdditional)
    local expectedType = type(expected)
    local actualType = type(actual)
    if expectedType == "number" or actualType == "number" then
        if numbersMatch(expected, actual) then
            return true
        end
        return false, path, expected, actual
    end
    if expectedType ~= actualType then
        return false, path, expected, actual
    end
    if expectedType ~= "table" then
        if expected == actual then
            return true
        end
        return false, path, expected, actual
    end
    for key, expectedChild in pairs(expected) do
        local childPath = path .. "." .. tostring(key)
        if actual[key] == nil then
            return false, childPath, expectedChild, nil
        end
        local matches, mismatchPath, expectedValue, actualValue =
            jsonValuesMatch(expectedChild, actual[key], childPath, allowAdditional)
        if not matches then
            return false, mismatchPath, expectedValue, actualValue
        end
    end
    if not allowAdditional then
        for key, actualChild in pairs(actual) do
            if expected[key] == nil then
                return false, path .. "." .. tostring(key), nil, actualChild
            end
        end
    end
    return true
end

local function verifyVocalModeSnapshot(rawVoice, expectedModes, errorCode, allowAdditional)
    if expectedModes == nil then
        return
    end
    local actualModes = type(rawVoice) == "table"
        and sanitizeForJson(rawVoice.vocalModeParams)
        or nil
    local matches, field, expectedValue, actualValue =
        jsonValuesMatch(
            expectedModes,
            actualModes,
            "vocalModes",
            allowAdditional == true
        )
    if not matches then
        raiseBridgeError(
            errorCode,
            "SynthV changed an unrequested Vocal Mode value",
            {
                field = field,
                expectedValue = valueOrNull(expectedValue),
                actualValue = valueOrNull(actualValue)
            }
        )
    end
end

local function verifyGroupVoiceChecks(rawVoice, checks, errorCode)
    if type(rawVoice) ~= "table" then
        raiseBridgeError(errorCode, "SynthV did not return voice properties after the update")
    end
    for index = 1, #checks do
        local check = checks[index]
        local actual
        if check.kind == "parameter" or check.kind == "unison" then
            actual = rawVoice[check.hostKey]
        else
            local vocalModes = rawVoice.vocalModeParams
            local mode = type(vocalModes) == "table" and vocalModes[check.modeName] or nil
            actual = type(mode) == "table" and mode[check.axis] or nil
        end
        if not numbersMatch(actual, check.expected) then
            raiseBridgeError(
                check.experimental and "UNSUPPORTED_HOST_CAPABILITY" or errorCode,
                "SynthV did not retain a requested group voice value",
                {
                    field = check.path,
                    requestedValue = check.expected,
                    actualValue = valueOrNull(actual),
                    experimental = check.experimental or false
                }
            )
        end
    end
end

local function prepareGroupVoiceUpdate(reference, payload)
    local currentVoice = safeCall(function()
        return reference:getVoice()
    end, {})
    if type(currentVoice) ~= "table" then
        currentVoice = {}
    end

    local voiceUpdate = {}
    local checks = {}
    local expectedVocalModes = nil
    local completeVocalModeUpdate = nil
    local allowAdditionalVocalModes = false
    local missingVocalModeNames = json.array()
    local visibleVocalModeNames = json.array()

    if isProvided(payload.parameters) then
        local parameters = requireObject(payload.parameters, "parameters")
        for key, _value in pairs(parameters) do
            if not GROUP_VOICE_PARAMETERS[key] then
                raiseBridgeError("INVALID_ARGUMENT", "parameters contains an unsupported field", {
                    field = key
                })
            end
        end
        for publicName, definition in pairs(GROUP_VOICE_PARAMETERS) do
            if isProvided(parameters[publicName]) then
                local value = requireFiniteNumber(
                    parameters[publicName],
                    "parameters." .. publicName,
                    definition.minimum,
                    definition.maximum
                )
                voiceUpdate[definition.hostKey] = value
                checks[#checks + 1] = {
                    kind = "parameter",
                    hostKey = definition.hostKey,
                    expected = value,
                    path = "parameters." .. publicName
                }
            end
        end
    end

    if isProvided(payload.vocalModes) then
        local updates = requireArray(payload.vocalModes, "vocalModes", 1, 64)
        local currentModes = currentVoice.vocalModeParams
        if type(currentModes) ~= "table" then
            currentModes = {}
        end
        for modeName, _mode in pairs(currentModes) do
            visibleVocalModeNames[#visibleVocalModeNames + 1] = modeName
        end
        table.sort(visibleVocalModeNames)
        local mergedModes = sanitizeForJson(currentModes)
        local sparseModes = {}
        local seenModes = {}
        for index = 1, #updates do
            local path = "vocalModes[" .. index .. "]"
            local update = requireObject(updates[index], path)
            for key, _value in pairs(update) do
                if key ~= "name" and key ~= "pitch" and key ~= "timbre" and key ~= "pronunciation" then
                    raiseBridgeError("INVALID_ARGUMENT", path .. " contains an unsupported field", {
                        field = key
                    })
                end
            end
            local modeName = requireString(update.name, path .. ".name", false)
            if seenModes[modeName] then
                raiseBridgeError("INVALID_ARGUMENT", "The same Vocal Mode appears more than once", {
                    name = modeName
                })
            end
            seenModes[modeName] = true
            local currentMode = currentModes[modeName]
            if type(currentMode) ~= "table" then
                currentMode = {}
                allowAdditionalVocalModes = true
                missingVocalModeNames[#missingVocalModeNames + 1] = modeName
            end
            local mergedMode = sanitizeForJson(currentMode)
            local sparseMode = {}
            local changed = false
            for _, axis in ipairs({ "pitch", "timbre", "pronunciation" }) do
                if isProvided(update[axis]) then
                    local value =
                        requireFiniteNumber(update[axis], path .. "." .. axis, 0, 150)
                    sparseMode[axis] = value
                    mergedMode[axis] = value
                    checks[#checks + 1] = {
                        kind = "vocalMode",
                        modeName = modeName,
                        axis = axis,
                        expected = value,
                        path = path .. "." .. axis
                    }
                    changed = true
                end
            end
            if not changed then
                raiseBridgeError("INVALID_ARGUMENT", path .. " must change at least one Vocal Mode axis")
            end
            sparseModes[modeName] = sparseMode
            mergedModes[modeName] = mergedMode
        end
        voiceUpdate.vocalModeParams = sparseModes
        expectedVocalModes = mergedModes
        completeVocalModeUpdate = mergedModes
    end

    if isProvided(payload.experimentalUnison) then
        local unison = requireObject(payload.experimentalUnison, "experimentalUnison")
        for key, _value in pairs(unison) do
            if key ~= "singers" and key ~= "spacing" then
                raiseBridgeError("INVALID_ARGUMENT", "experimentalUnison contains an unsupported field", {
                    field = key
                })
            end
        end
        if isProvided(unison.singers) then
            if type(currentVoice.singers) ~= "number" then
                raiseBridgeError(
                    "UNSUPPORTED_HOST_CAPABILITY",
                    "The current SynthV host does not return the experimental singers field"
                )
            end
            local singers = requireInteger(unison.singers, "experimentalUnison.singers", 1, 128)
            voiceUpdate.singers = singers
            checks[#checks + 1] = {
                kind = "unison",
                hostKey = "singers",
                expected = singers,
                path = "experimentalUnison.singers",
                experimental = true
            }
        end
        if isProvided(unison.spacing) then
            if type(currentVoice.spacing) ~= "number" then
                raiseBridgeError(
                    "UNSUPPORTED_HOST_CAPABILITY",
                    "The current SynthV host does not return the experimental spacing field"
                )
            end
            local spacing = requireFiniteNumber(unison.spacing, "experimentalUnison.spacing", 0, 1)
            voiceUpdate.spacing = spacing
            checks[#checks + 1] = {
                kind = "unison",
                hostKey = "spacing",
                expected = spacing,
                path = "experimentalUnison.spacing",
                experimental = true
            }
        end
    end

    if next(voiceUpdate) == nil then
        raiseBridgeError("INVALID_ARGUMENT", "At least one group voice field must be supplied")
    end

    local function validateCandidate(candidateUpdate)
        local candidate = reference:clone()
        local valid, validationError = pcall(function()
            candidate:setVoice(candidateUpdate)
        end)
        if not valid then
            return false, setmetatable({
                code = "INVALID_ARGUMENT",
                message = "SynthV rejected the requested group voice changes",
                details = {
                    cause = tostring(validationError)
                }
            }, BRIDGE_ERROR_MT)
        end
        local candidateVoice = safeCall(function()
            return candidate:getVoice()
        end, nil)
        local verified, verificationError = pcall(function()
            verifyGroupVoiceChecks(candidateVoice, checks, "HOST_POSTCONDITION_FAILED")
            verifyVocalModeSnapshot(
                candidateVoice,
                expectedVocalModes,
                "HOST_POSTCONDITION_FAILED",
                allowAdditionalVocalModes
            )
        end)
        if not verified then
            return false, verificationError
        end
        return true
    end

    local valid, validationError = validateCandidate(voiceUpdate)
    if not valid and completeVocalModeUpdate ~= nil then
        local completeUpdate = {}
        for key, value in pairs(voiceUpdate) do
            completeUpdate[key] = value
        end
        completeUpdate.vocalModeParams = completeVocalModeUpdate
        local completeValid, completeError = validateCandidate(completeUpdate)
        if completeValid then
            return completeUpdate, checks, expectedVocalModes, allowAdditionalVocalModes
        end
        validationError = completeError or validationError
    end
    if not valid then
        if #missingVocalModeNames > 0
            and type(validationError) == "table"
            and validationError.code == "INVALID_ARGUMENT" then
            raiseBridgeError(
                "VOCAL_MODE_NOT_FOUND",
                "SynthV rejected one or more Vocal Mode names; ask the user for the exact names shown for the current singer",
                {
                    requestedNames = missingVocalModeNames,
                    currentlyVisibleNames = visibleVocalModeNames,
                    cause = validationError.details
                        and validationError.details.cause
                        or validationError.message,
                    requiredUserInput = {
                        kind = "vocal_mode_names",
                        instruction =
                            "Ask the user for the exact Vocal Mode names shown in SynthV for the currently selected singer, preserving spelling and capitalization.",
                        retry =
                            "Retry one batched set_group_voice request with the user-provided names.",
                        doNotRetryGuesses = true
                    }
                }
            )
        end
        error(validationError, 0)
    end

    return voiceUpdate, checks, expectedVocalModes, allowAdditionalVocalModes
end

-- Reference edits use the host's getVoice keys. Convert them to the same
-- checked updates as set_group_voice before handing anything to setVoice.
runtimeState.prepareReferenceVoice = function(reference, voice)
    if voice == nil then return nil end
    local payload = {}
    local parameters = {}
    local unison = {}
    local names = {}
    for name, definition in pairs(GROUP_VOICE_PARAMETERS) do
        names[definition.hostKey] = name
    end
    for key, value in pairs(voice) do
        if not isProvided(value) then
            raiseBridgeError("INVALID_ARGUMENT", "Voice properties cannot be null", { field = "voice." .. key })
        elseif names[key] then
            parameters[names[key]] = value
        elseif key == "singers" or key == "spacing" then
            unison[key] = value
        elseif key == "vocalModeParams" then
            payload.vocalModes = json.array()
            for name, axes in pairs(requireObject(value, "voice.vocalModeParams")) do
                local mode = { name = name }
                for axis, amount in pairs(requireObject(axes, "voice.vocalModeParams." .. name)) do
                    if axis == "name" or not isProvided(amount) then
                        raiseBridgeError("INVALID_ARGUMENT", "Invalid Vocal Mode axis", { field = axis })
                    end
                    mode[axis] = amount
                end
                table.insert(payload.vocalModes, mode)
            end
        else
            raiseBridgeError("INVALID_ARGUMENT",
                "Unsupported voice field: " .. key .. ". Select the singer in SynthV.",
                { field = "voice." .. key })
        end
    end
    if next(parameters) then payload.parameters = parameters end
    if next(unison) then payload.experimentalUnison = unison end
    local update, checks, modes, allowAdditional = prepareGroupVoiceUpdate(reference, payload)
    return {
        update = update,
        matches = function(rawVoice)
            return runtimeState.groupVoiceChecksSatisfied(rawVoice, checks, modes, allowAdditional)
        end
    }
end

local function serializeAutomation(group, parameterName, breadcrumbPrefix)
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".getParameter.before"
        )
    end
    local ok, automationOrError = pcall(function()
        return group:getParameter(parameterName)
    end)
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".getParameter.after"
        )
    end
    if not ok or not automationOrError then
        raiseBridgeError("PARAMETER_NOT_FOUND", "SynthV does not expose this automation parameter", {
            parameter = parameterName,
            cause = ok and nil or tostring(automationOrError)
        })
    end

    local automation = automationOrError
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".getDefinition.before"
        )
    end
    local definition = automation:getDefinition()
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".getDefinition.after"
        )
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".getAllPoints.before"
        )
    end
    local rawPoints = automation:getAllPoints()
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".getAllPoints.after"
        )
    end
    local points = json.array()
    for index = 1, #rawPoints do
        local point = rawPoints[index]
        points[#points + 1] = {
            position = point[1],
            value = point[2]
        }
    end

    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".getType.before"
        )
    end
    local parameterType = automation:getType()
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".getType.after"
        )
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".getInterpolationMethod.before"
        )
    end
    local interpolation = automation:getInterpolationMethod()
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".getInterpolationMethod.after"
        )
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".groupUuid.before"
        )
    end
    local groupUuid = group:getUUID()
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".groupUuid.after"
        )
    end
    local fingerprint = table.concat({
        groupUuid,
        parameterType,
        interpolation,
        json.encode(points)
    }, "|")

    return automation, {
        parameter = parameterType,
        interpolation = interpolation,
        definition = definition,
        fingerprint = fingerprint,
        pointCount = #points,
        points = points
    }
end

runtimeState.automationValuesEqual = function(expected, actual)
    if expected == actual then return true end
    if type(expected) ~= "number" or type(actual) ~= "number" then
        return false
    end
    local normalized = string.unpack("f", string.pack("f", expected))
    return actual == normalized
end

runtimeState.automationPointsEqual = function(expected, actual)
    if #expected ~= #actual then return false end
    for index = 1, #expected do
        if expected[index].position ~= actual[index].position
            or not runtimeState.automationValuesEqual(
                expected[index].value,
                actual[index].value
            ) then
            return false
        end
    end
    return true
end

local CLONE_STATE = {
    automationParameters = {
        "pitchDelta",
        "vibratoEnv",
        "loudness",
        "tension",
        "breathiness",
        "voicing",
        "gender",
        "toneShift",
        "mouthOpening",
        "rapIntonation"
    }
}

function CLONE_STATE.requireState(callback, capability)
    local ok, valueOrError = pcall(callback)
    if not ok or valueOrError == nil then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            "SynthV could not provide authoritative state required to verify clone ownership",
            {
                capability = capability,
                cause =
                    ok
                        and "authoritative getter returned nil"
                        or tostring(valueOrError)
            }
        )
    end
    return valueOrError
end

function CLONE_STATE.pitchControls(group)
    local controls = json.array()
    local count = CLONE_STATE.requireState(function()
        return group:getNumPitchControls()
    end, "NoteGroup.getNumPitchControls")
    for controlIndex = 1, count do
        local control = CLONE_STATE.requireState(function()
            return group:getPitchControl(controlIndex)
        end, "NoteGroup.getPitchControl")
        controls[#controls + 1] =
            serializePitchControl(group, control, controlIndex)
    end
    return controls
end

function CLONE_STATE.referenceFingerprint(reference)
    local instrumental = CLONE_STATE.requireState(function()
        return reference:isInstrumental()
    end, "NoteGroupReference.isInstrumental")
    local targetUuid = ""
    local voice = {}
    if not instrumental then
        local target = CLONE_STATE.requireState(function()
            return reference:getTarget()
        end, "NoteGroupReference.getTarget")
        targetUuid = target:getUUID()
        voice = CLONE_STATE.requireState(function()
            return reference:getVoice()
        end, "NoteGroupReference.getVoice")
    end
    return table.concat({
        instrumental and "instrumental" or "vocal",
        targetUuid,
        tostring(CLONE_STATE.requireState(function()
            return reference:isMain()
        end, "NoteGroupReference.isMain")),
        tostring(CLONE_STATE.requireState(function()
            return reference:isMuted()
        end, "NoteGroupReference.isMuted")),
        tostring(CLONE_STATE.requireState(function()
            return reference:getTimeOffset()
        end, "NoteGroupReference.getTimeOffset")),
        tostring(CLONE_STATE.requireState(function()
            return reference:getPitchOffset()
        end, "NoteGroupReference.getPitchOffset")),
        tostring(CLONE_STATE.requireState(function()
            return reference:getOnset()
        end, "NoteGroupReference.getOnset")),
        tostring(CLONE_STATE.requireState(function()
            return reference:getDuration()
        end, "NoteGroupReference.getDuration")),
        json.encode(sanitizeForJson(voice))
    }, "|")
end

runtimeState.cloneReferenceLocalFingerprint = function(reference)
    local instrumental = CLONE_STATE.requireState(function()
        return reference:isInstrumental()
    end, "NoteGroupReference.isInstrumental")
    local targetUuid = ""
    local voice = {}
    if not instrumental then
        local target = CLONE_STATE.requireState(function()
            return reference:getTarget()
        end, "NoteGroupReference.getTarget")
        targetUuid = target:getUUID()
        voice = CLONE_STATE.requireState(function()
            return reference:getVoice()
        end, "NoteGroupReference.getVoice")
    end
    return table.concat({
        instrumental and "instrumental" or "vocal",
        targetUuid,
        tostring(CLONE_STATE.requireState(function()
            return reference:isMain()
        end, "NoteGroupReference.isMain")),
        tostring(CLONE_STATE.requireState(function()
            return reference:isMuted()
        end, "NoteGroupReference.isMuted")),
        tostring(CLONE_STATE.requireState(function()
            return reference:getTimeOffset()
        end, "NoteGroupReference.getTimeOffset")),
        tostring(CLONE_STATE.requireState(function()
            return reference:getPitchOffset()
        end, "NoteGroupReference.getPitchOffset")),
        json.encode(sanitizeForJson(voice))
    }, "|")
end

local function snapshotCloneSourceGroup(group, reference, breadcrumbPrefix)
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".notes.before"
        )
    end
    local notes = json.array()
    for noteIndex = 1, group:getNumNotes() do
        notes[#notes + 1] =
            makeNoteFingerprint(
                group:getUUID(),
                noteIndex,
                group:getNote(noteIndex)
            )
    end
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".notes.after"
        )
    end
    local automationNames = {}
    local seenAutomationNames = {}
    local function addAutomationName(parameter)
        if not seenAutomationNames[parameter] then
            seenAutomationNames[parameter] = true
            automationNames[#automationNames + 1] = parameter
        end
    end
    for index = 1, #CLONE_STATE.automationParameters do
        addAutomationName(CLONE_STATE.automationParameters[index])
    end
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".voice.before"
        )
    end
    local voice = CLONE_STATE.requireState(function()
        return reference:getVoice()
    end, "NoteGroupReference.getVoice")
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".voice.after"
        )
    end
    if type(voice.vocalModeParams) == "table" then
        for vocalModeName, _value in pairs(voice.vocalModeParams) do
            addAutomationName("vocalMode_" .. tostring(vocalModeName))
        end
    end
    table.sort(automationNames)
    local automations = json.array()
    for index = 1, #automationNames do
        local checkpointParameter =
            automationNames[index]:match("^vocalMode_")
                and "vocalMode"
                or automationNames[index]
        local automationBreadcrumbPrefix =
            breadcrumbPrefix
                and breadcrumbPrefix
                    .. ".automation."
                    .. checkpointParameter
                or nil
        if breadcrumbPrefix then
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                automationBreadcrumbPrefix .. ".before"
            )
        end
        local _automation, serialized =
            serializeAutomation(
                group,
                automationNames[index],
                automationBreadcrumbPrefix
            )
        if breadcrumbPrefix then
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                automationBreadcrumbPrefix .. ".after"
            )
        end
        automations[#automations + 1] = {
            parameter = serialized.parameter,
            interpolation = serialized.interpolation,
            pointCount = serialized.pointCount,
            points = serialized.points
        }
    end
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".pitchControls.before"
        )
    end
    local pitchControls = CLONE_STATE.pitchControls(group)
    if breadcrumbPrefix then
        runtimeState.writeCrashBreadcrumb(
            "clone_group_reference",
            breadcrumbPrefix .. ".pitchControls.after"
        )
    end
    return json.encode({
        groupUuid = group:getUUID(),
        notes = notes,
        automations = automations,
        pitchControls = pitchControls
    })
end

local function snapshotCloneSourceReferences(track)
    local references = json.array()
    for groupIndex = 1, track:getNumGroups() do
        local reference = track:getGroupReference(groupIndex)
        local instrumental = reference:isInstrumental()
        local target = instrumental and nil or reference:getTarget()
        references[#references + 1] = {
            groupIndex = groupIndex,
            instrumental = instrumental,
            groupUuid = target and target:getUUID() or JSON_NULL,
            fingerprint = CLONE_STATE.referenceFingerprint(reference)
        }
    end
    return json.encode(references)
end

function CLONE_STATE.track(track, trackIndex)
    local rawDisplayColor = CLONE_STATE.requireState(function()
        return track:getDisplayColor()
    end, "Track.getDisplayColor")
    local color = describeDisplayColor(rawDisplayColor)
    return json.encode({
        trackIndex = trackIndex,
        fingerprint = makeTrackFingerprint(track),
        mainGroupUuid = getMainGroupUuid(track),
        name = track:getName(),
        displayColor = color.displayColor,
        displayColorArgb = color.displayColorArgb or JSON_NULL,
        displayColorRgb = color.displayColorRgb or JSON_NULL,
        displayOrder = CLONE_STATE.requireState(function()
            return track:getDisplayOrder()
        end, "Track.getDisplayOrder"),
        duration = track:getDuration(),
        groupCount = track:getNumGroups(),
        noteCount = countTrackNotes(track),
        bounced = CLONE_STATE.requireState(function()
            return track:isBounced()
        end, "Track.isBounced"),
        mixer = serializeMixer(track)
    })
end

local function verifyPreparedAutomation(
    automation,
    clearMode,
    rangeBegin,
    rangeEnd,
    preparedPoints
)
    local expected = {}
    for index = 1, #preparedPoints do
        local point = preparedPoints[index]
        expected[point.position] = point.value
    end
    local actual = {}
    local allPoints = automation:getAllPoints()
    for index = 1, #allPoints do
        actual[allPoints[index][1]] = allPoints[index][2]
    end

    for position, value in pairs(expected) do
        if actual[position] == nil or not numbersMatch(actual[position], value) then
            raiseBridgeError(
                "HOST_POSTCONDITION_FAILED",
                "SynthV did not retain an Automation control point",
                {
                    position = position,
                    expectedPointPresent = true,
                    actualPointPresent = actual[position] ~= nil
                }
            )
        end
    end

    if clearMode == "all" then
        for position, _value in pairs(actual) do
            if expected[position] == nil then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV retained an unexpected Automation control point after clear-all",
                    {
                        position = position,
                        clearMode = clearMode
                    }
                )
            end
        end
    elseif clearMode == "range" then
        for position, _value in pairs(actual) do
            if position >= rangeBegin
                and position <= rangeEnd
                and expected[position] == nil then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV retained an Automation control point inside the cleared closed range",
                    {
                        position = position,
                        rangeBegin = rangeBegin,
                        rangeEnd = rangeEnd
                    }
                )
            end
        end
    end
end

local function removeAutomationClosedRange(automation, rangeBegin, rangeEnd)
    automation:remove(rangeBegin, rangeEnd)
    automation:remove(rangeEnd)
end

local function requireAutomationDefinitionRange(definition, path, parameterName)
    if type(definition) ~= "table"
        or type(definition.range) ~= "table"
        or type(definition.range[1]) ~= "number"
        or type(definition.range[2]) ~= "number" then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            "SynthV did not provide a usable Automation definition.range",
            {
                capability = "Automation.getDefinition().range",
                field = path,
                parameter = parameterName
            }
        )
    end
    local minimum = requireFiniteNumber(
        definition.range[1],
        path .. "[1]"
    )
    local maximum = requireFiniteNumber(
        definition.range[2],
        path .. "[2]"
    )
    if minimum > maximum then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            "SynthV returned an invalid Automation definition.range",
            {
                capability = "Automation.getDefinition().range",
                field = path,
                parameter = parameterName,
                minimum = minimum,
                maximum = maximum
            }
        )
    end
    return minimum, maximum
end

local function serializeTimeAxis(timeAxis)
    local rawTempoMarks = timeAxis:getAllTempoMarks()
    local tempoMarks = json.array()
    for index = 1, #rawTempoMarks do
        local mark = rawTempoMarks[index]
        tempoMarks[#tempoMarks + 1] = {
            position = mark.position,
            positionSeconds = mark.positionSeconds,
            bpm = mark.bpm
        }
    end

    local rawMeasureMarks = timeAxis:getAllMeasureMarks()
    local measureMarks = json.array()
    for index = 1, #rawMeasureMarks do
        local mark = rawMeasureMarks[index]
        measureMarks[#measureMarks + 1] = {
            measure = mark.position,
            position = mark.position,
            positionBlick = mark.positionBlick,
            numerator = mark.numerator,
            denominator = mark.denominator
        }
    end

    return {
        fingerprint = json.encode({
            tempoMarks = tempoMarks,
            measureMarks = measureMarks
        }),
        tempoMarkCount = #tempoMarks,
        tempoMarks = tempoMarks,
        measureMarkCount = #measureMarks,
        measureMarks = measureMarks
    }
end

local function validateExpectedFingerprint(actual, expected, staleCode, message)
    if expected and actual ~= expected then
        raiseBridgeError(
            staleCode,
            message,
            fingerprintMismatchDetails(expected, actual)
        )
    end
end

local function validateReferenceFingerprint(reference, expected, trackIndex, groupIndex)
    if not expected then
        return
    end
    local actual = makeReferenceFingerprint(reference)
    if actual ~= expected then
        local details = fingerprintMismatchDetails(expected, actual)
        details.trackIndex = trackIndex
        details.groupIndex = groupIndex
        raiseBridgeError(
            "STALE_GROUP_REFERENCE",
            "The group reference changed after it was read",
            details
        )
    end
end

local function resolveLibraryGroup(payload)
    local project = getProject()
    local group = nil
    local libraryIndex = nil
    if isProvided(payload.groupUuid) then
        local groupUuid = requireString(payload.groupUuid, "groupUuid", false)
        group = safeCall(function()
            return project:getNoteGroup(groupUuid)
        end, nil)
        if group then
            libraryIndex = safeCall(function()
                return group:getIndexInParent()
            end, nil)
        end
    elseif isProvided(payload.libraryIndex) then
        libraryIndex = requireInteger(
            payload.libraryIndex,
            "libraryIndex",
            1,
            project:getNumNoteGroupsInLibrary()
        )
        group = project:getNoteGroup(libraryIndex)
    else
        raiseBridgeError("INVALID_ARGUMENT", "Supply groupUuid or libraryIndex")
    end

    if not group then
        raiseBridgeError("GROUP_NOT_FOUND", "The note group is not present in the project library")
    end
    if not libraryIndex then
        local groupUuid = group:getUUID()
        for index = 1, project:getNumNoteGroupsInLibrary() do
            if project:getNoteGroup(index):getUUID() == groupUuid then
                libraryIndex = index
                break
            end
        end
    end

    validateExpectedFingerprint(
        makeLibraryGroupFingerprint(group),
        optionalString(payload.expectedFingerprint, "expectedFingerprint", false),
        "STALE_LIBRARY_GROUP",
        "The library note group changed after it was read"
    )
    return project, group, libraryIndex
end

local function resolvePitchControl(payload)
    local project, track, trackIndex, reference, group, groupIndex = resolveGroup(payload)
    local count = group:getNumPitchControls()
    local controlIndex = requireInteger(payload.pitchControlIndex, "pitchControlIndex", 1, count)
    local control = group:getPitchControl(controlIndex)
    local serialized = serializePitchControl(group, control, controlIndex)
    validateExpectedFingerprint(
        serialized.fingerprint,
        optionalString(payload.fingerprint, "fingerprint", false),
        "STALE_PITCH_CONTROL",
        "The pitch control changed after it was read"
    )
    return project, track, trackIndex, reference, group, groupIndex, control, controlIndex, serialized
end

local function locateReference(reference)
    if not reference then
        return nil
    end

    local parentTrack = safeCall(function()
        return reference:getParent()
    end, nil)
    if parentTrack then
        local trackIndex = safeCall(function()
            return parentTrack:getIndexInParent()
        end, nil)
        local groupIndex = safeCall(function()
            return reference:getIndexInParent()
        end, nil)
        if trackIndex and groupIndex then
            return {
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = reference:isInstrumental() and nil or reference:getTarget():getUUID(),
                instrumental = reference:isInstrumental(),
                main = reference:isMain()
            }
        end
    end

    local project = getProject()
    for trackIndex = 1, project:getNumTracks() do
        local track = project:getTrack(trackIndex)
        for groupIndex = 1, track:getNumGroups() do
            local candidate = track:getGroupReference(groupIndex)
            if candidate == reference then
                return {
                    trackIndex = trackIndex,
                    groupIndex = groupIndex,
                    groupUuid = candidate:isInstrumental() and nil or candidate:getTarget():getUUID(),
                    instrumental = candidate:isInstrumental(),
                    main = candidate:isMain()
                }
            end
        end
    end
    return nil
end

local function locatorsMatch(left, right)
    if not left or not right then
        return false
    end
    return left.trackIndex == right.trackIndex
        and left.groupIndex == right.groupIndex
        and left.groupUuid == right.groupUuid
end

local function getTargetSelectionContext(reference, group)
    local target = locateReference(reference)
    local mainEditor = SV:getMainEditor()
    local currentReference = safeCall(function()
        return mainEditor:getCurrentGroup()
    end, nil)
    local current = locateReference(currentReference)
    local pianoRollSelected = false
    local arrangementSelected = false
    local selectedNoteIndices = {}

    local pianoRollSelection = safeCall(function()
        return mainEditor:getSelection()
    end, nil)
    if pianoRollSelection then
        local selectedGroups = safeCall(function()
            return pianoRollSelection:getSelectedGroups()
        end, {})
        for index = 1, #selectedGroups do
            if locatorsMatch(target, locateReference(selectedGroups[index])) then
                pianoRollSelected = true
                break
            end
        end
        if group and locatorsMatch(target, current) then
            local selectedNotes = safeCall(function()
                return pianoRollSelection:getSelectedNotes()
            end, {})
            for index = 1, #selectedNotes do
                local noteIndex = safeCall(function()
                    return selectedNotes[index]:getIndexInParent()
                end, nil)
                if type(noteIndex) == "number" then
                    selectedNoteIndices[noteIndex] = true
                end
            end
        end
    end

    local arrangementSelection = safeCall(function()
        return SV:getArrangement():getSelection()
    end, nil)
    if arrangementSelection then
        local selectedGroups = safeCall(function()
            return arrangementSelection:getSelectedGroups()
        end, {})
        for index = 1, #selectedGroups do
            if locatorsMatch(target, locateReference(selectedGroups[index])) then
                arrangementSelected = true
                break
            end
        end
    end

    local selectedNoteCount = 0
    for _noteIndex, _selected in pairs(selectedNoteIndices) do
        selectedNoteCount = selectedNoteCount + 1
    end
    local currentEditorGroup = locatorsMatch(target, current)
    return {
        currentEditorGroup = currentEditorGroup,
        pianoRollGroupSelected = pianoRollSelected,
        arrangementGroupSelected = arrangementSelected,
        targetGroupSelected =
            currentEditorGroup or pianoRollSelected or arrangementSelected,
        selectedNoteCount = selectedNoteCount
    }, selectedNoteIndices
end

local function validateCurrentEditorGroupGuard(payload, reference, group)
    local requireCurrentEditorGroup =
        optionalBoolean(payload.requireCurrentEditorGroup, "requireCurrentEditorGroup")
    local context, selectedNoteIndices = getTargetSelectionContext(reference, group)
    if requireCurrentEditorGroup == true and not context.currentEditorGroup then
        raiseBridgeError(
            "SELECTION_MISMATCH",
            "The target group is not the current piano-roll group",
            {
                target = locateReference(reference),
                selectionContext = context
            }
        )
    end
    return context, selectedNoteIndices
end

local function validateFingerprint(group, noteIndex, expectedFingerprint)
    local noteCount = group:getNumNotes()
    requireInteger(noteIndex, "noteIndex", 1, noteCount)
    local note = group:getNote(noteIndex)
    local actual = makeNoteFingerprint(group:getUUID(), noteIndex, note)
    if actual ~= expectedFingerprint then
        local details = fingerprintMismatchDetails(expectedFingerprint, actual)
        details.noteIndex = noteIndex
        raiseBridgeError(
            "STALE_NOTE",
            "The note changed after it was read; read the group again before writing",
            details
        )
    end
    return note
end

local NOTE_CHANGE_KEYS = {
    onset = true,
    duration = true,
    pitch = true,
    lyrics = true,
    phonemes = true,
    detune = true,
    languageOverride = true,
    musicalType = true,
    pitchAutoMode = true,
    rapAccent = true,
    attributes = true
}

local function applyPitchAutoMode(note, value, path)
    local readOk, currentValue = pcall(function()
        return note:getPitchAutoMode()
    end)
    if readOk and type(currentValue) == "boolean" and currentValue == value then
        return
    end

    -- SynthV 2.3.0 exposes host methods as callable userdata, not Lua
    -- functions, so only presence identifies the setter.
    local setterAvailable = safeCall(function()
        return note.setPitchAutoMode ~= nil
    end, false)
    if not setterAvailable then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            "This SynthV Lua host cannot change pitchAutoMode",
            {
                capability = "Note.setPitchAutoMode",
                field = path,
                requestedValue = value,
                currentValue = readOk and currentValue or JSON_NULL
            }
        )
    end

    local writeOk, writeError = pcall(function()
        note:setPitchAutoMode(value)
    end)
    if not writeOk then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            "This SynthV Lua host rejected a pitchAutoMode change",
            {
                capability = "Note.setPitchAutoMode",
                field = path,
                requestedValue = value,
                cause = tostring(writeError)
            }
        )
    end

    local verifyOk, actualValue = pcall(function()
        return note:getPitchAutoMode()
    end)
    if verifyOk and type(actualValue) == "boolean" and actualValue ~= value then
        raiseBridgeError(
            "HOST_POSTCONDITION_FAILED",
            "SynthV did not retain the requested pitchAutoMode value",
            {
                capability = "Note.setPitchAutoMode",
                field = path,
                requestedValue = value,
                actualValue = actualValue
            }
        )
    end
end

local function applyPreparedNoteChanges(note, changes, path)
    if changes.onset ~= nil and changes.duration ~= nil then
        note:setTimeRange(changes.onset, changes.duration)
    else
        if changes.onset ~= nil then
            note:setOnset(changes.onset)
        end
        if changes.duration ~= nil then
            note:setDuration(changes.duration)
        end
    end
    if changes.pitch ~= nil then
        note:setPitch(changes.pitch)
    end
    if changes.lyrics ~= nil then
        note:setLyrics(changes.lyrics)
    end
    if changes.phonemes ~= nil then
        note:setPhonemes(changes.phonemes)
    end
    if changes.detune ~= nil then
        note:setDetune(changes.detune)
    end
    if changes.languageOverride ~= nil then
        note:setLanguageOverride(changes.languageOverride)
    end
    if changes.musicalType ~= nil then
        note:setMusicalType(changes.musicalType)
    end
    if changes.pitchAutoMode ~= nil then
        applyPitchAutoMode(note, changes.pitchAutoMode, path .. ".pitchAutoMode")
    end
    if changes.rapAccent ~= nil then
        note:setRapAccent(changes.rapAccent)
    end
    if changes.attributes ~= nil then
        note:setAttributes(changes.attributes)
    end
end

local function prepareNoteChanges(note, changes, path)
    changes = requireObject(changes, path)
    for key, _value in pairs(changes) do
        if not NOTE_CHANGE_KEYS[key] then
            raiseBridgeError("INVALID_ARGUMENT", path .. " contains an unsupported field", {
                field = key
            })
        end
    end

    local prepared = {}
    if isProvided(changes.onset) then
        prepared.onset = requireInteger(changes.onset, path .. ".onset", 0)
    end
    if isProvided(changes.duration) then
        prepared.duration = requireInteger(changes.duration, path .. ".duration", 1)
    end
    if isProvided(changes.pitch) then
        prepared.pitch = requireInteger(changes.pitch, path .. ".pitch", 0, 127)
    end
    if isProvided(changes.lyrics) then
        prepared.lyrics = requireString(changes.lyrics, path .. ".lyrics", true)
    end
    if isProvided(changes.phonemes) then
        prepared.phonemes = requireString(changes.phonemes, path .. ".phonemes", true)
    end
    if isProvided(changes.detune) then
        prepared.detune = requireFiniteNumber(changes.detune, path .. ".detune")
    end
    if isProvided(changes.languageOverride) then
        prepared.languageOverride = HOST_2_3.requireNoteLanguageOverride(
            changes.languageOverride,
            path .. ".languageOverride"
        )
    end
    if isProvided(changes.musicalType) then
        local musicalType = requireString(changes.musicalType, path .. ".musicalType", false)
        if musicalType ~= "sing" and musicalType ~= "rap" then
            raiseBridgeError("INVALID_ARGUMENT", path .. ".musicalType must be sing or rap")
        end
        prepared.musicalType = musicalType
    end
    if isProvided(changes.pitchAutoMode) then
        prepared.pitchAutoMode = requireBoolean(changes.pitchAutoMode, path .. ".pitchAutoMode")
    end
    if isProvided(changes.rapAccent) then
        local rapAccent = requireString(changes.rapAccent, path .. ".rapAccent", true)
        if rapAccent ~= "" and not rapAccent:match("^[1-5]$") then
            raiseBridgeError("INVALID_ARGUMENT", path .. ".rapAccent must be empty or 1..5")
        end
        prepared.rapAccent = rapAccent
    end
    if isProvided(changes.attributes) then
        prepared.attributes = requireObject(changes.attributes, path .. ".attributes")
    end

    if next(prepared) == nil then
        raiseBridgeError("INVALID_ARGUMENT", "Each edit must contain at least one changed field")
    end

    -- Validate the complete mutation against SynthV before creating an undo
    -- record or touching any project-owned note. This keeps a malformed batch
    -- from partially applying when a later setter rejects a value.
    local candidate = note:clone()
    local ok, validationError = pcall(function()
        applyPreparedNoteChanges(candidate, prepared, path)
    end)
    if not ok then
        if type(validationError) == "table" and getmetatable(validationError) == BRIDGE_ERROR_MT then
            error(validationError, 0)
        end
        raiseBridgeError("INVALID_ARGUMENT", "SynthV rejected the requested note changes", {
            cause = tostring(validationError)
        })
    end

    return prepared
end

local PHONEME_ATTRIBUTE_KEYS = {
    leftOffset = true,
    position = true,
    activity = true,
    strength = true
}

local PHONEME_ATTRIBUTE_RANGES = {
    position = { minimum = 0, maximum = 1 },
    activity = { minimum = 0, maximum = 1 },
    strength = { minimum = -1, maximum = 1 }
}

local function preparePhonemeAttributes(value, path)
    local input = requireArray(value, path, 0, 256)
    local result = json.array()
    for index = 1, #input do
        local attributePath = path .. "[" .. index .. "]"
        local attribute = requireObject(input[index], attributePath)
        local prepared = {}
        for key, rawValue in pairs(attribute) do
            if not PHONEME_ATTRIBUTE_KEYS[key] then
                raiseBridgeError("INVALID_ARGUMENT", attributePath .. " contains an unsupported field", {
                    field = key
                })
            end
            local range = PHONEME_ATTRIBUTE_RANGES[key]
            prepared[key] = requireFiniteNumber(
                rawValue,
                attributePath .. "." .. key,
                range and range.minimum or nil,
                range and range.maximum or nil
            )
        end
        if next(prepared) == nil then
            raiseBridgeError("INVALID_ARGUMENT", attributePath .. " must change at least one field")
        end
        result[#result + 1] = prepared
    end
    return result
end

local function verifyPhonemePostconditions(note, prepared, path, phase)
    local function fail(field, requestedValue, actualValue)
        raiseBridgeError(
            "HOST_POSTCONDITION_FAILED",
            "SynthV did not retain a requested phoneme property",
            {
                capability = "Note.phonemeProperties",
                field = field,
                phase = phase,
                requestedValue = valueOrNull(requestedValue),
                actualValue = valueOrNull(actualValue)
            }
        )
    end

    if prepared.phonemes ~= nil then
        local actual = note:getPhonemes()
        if actual ~= prepared.phonemes then
            fail(path .. ".phonemeSequence", prepared.phonemes, actual)
        end
    end
    if prepared.languageOverride ~= nil then
        local actual = safeCall(function()
            return note:getLanguageOverride()
        end, nil)
        if actual ~= prepared.languageOverride then
            fail(path .. ".languageOverride", prepared.languageOverride, actual)
        end
    end
    if prepared.attributes == nil then
        return
    end

    local actualAttributes = note:getAttributes()
    if type(actualAttributes) ~= "table" then
        fail(path .. ".attributes", prepared.attributes, actualAttributes)
    end
    for key, expected in pairs(prepared.attributes) do
        if key ~= "phonemes" then
            local actual = actualAttributes[key]
            local matches = type(expected) == "number"
                and numbersMatch(expected, actual)
                or actual == expected
            if not matches then
                fail(path .. "." .. key, expected, actual)
            end
        else
            local actualPhonemes = actualAttributes.phonemes
            if type(actualPhonemes) ~= "table" then
                fail(path .. ".phonemeAttributes", expected, actualPhonemes)
            end
            if #actualPhonemes ~= #expected then
                fail(
                    path .. ".phonemeAttributes.length",
                    #expected,
                    #actualPhonemes
                )
            end
            for phonemeIndex = 1, #expected do
                local expectedPhoneme = expected[phonemeIndex]
                local actualPhoneme = actualPhonemes[phonemeIndex]
                if type(actualPhoneme) ~= "table" then
                    fail(
                        path .. ".phonemeAttributes[" .. phonemeIndex .. "]",
                        expectedPhoneme,
                        actualPhoneme
                    )
                end
                for attribute, expectedValue in pairs(expectedPhoneme) do
                    local actualValue = actualPhoneme[attribute]
                    if not numbersMatch(expectedValue, actualValue) then
                        fail(
                            path .. ".phonemeAttributes[" .. phonemeIndex .. "]." .. attribute,
                            expectedValue,
                            actualValue
                        )
                    end
                end
            end
        end
    end
end

local function preparePhonemePropertyChanges(note, changes, path)
    changes = requireObject(changes, path)
    local allowedKeys = {
        phonemeSequence = true,
        languageOverride = true,
        phonesetOverride = true,
        evenSyllableDuration = true,
        phonemeAttributes = true
    }
    for key, _value in pairs(changes) do
        if not allowedKeys[key] then
            raiseBridgeError("INVALID_ARGUMENT", path .. " contains an unsupported field", {
                field = key
            })
        end
    end

    local mapped = {}
    if isProvided(changes.phonemeSequence) then
        local phonemeSequence = requireString(changes.phonemeSequence, path .. ".phonemeSequence", true)
        if #phonemeSequence > 4000 then
            raiseBridgeError("INVALID_ARGUMENT", path .. ".phonemeSequence must be at most 4000 bytes")
        end
        mapped.phonemes = phonemeSequence
    end
    if isProvided(changes.languageOverride) then
        mapped.languageOverride = changes.languageOverride
    end

    local attributes = {}
    if isProvided(changes.phonesetOverride) then
        local phonesetOverride = requireString(
            changes.phonesetOverride,
            path .. ".phonesetOverride",
            true
        )
        if #phonesetOverride > 200 then
            raiseBridgeError("INVALID_ARGUMENT", path .. ".phonesetOverride must be at most 200 bytes")
        end
        local currentAttributes = safeCall(function()
            return note:getAttributes()
        end, nil)
        attributes[HOST_2_3.phonesetAttributeKey(currentAttributes)] = phonesetOverride
    end
    if isProvided(changes.evenSyllableDuration) then
        attributes.evenSyllableDuration = requireBoolean(
            changes.evenSyllableDuration,
            path .. ".evenSyllableDuration"
        )
    end
    if isProvided(changes.phonemeAttributes) then
        attributes.phonemes = preparePhonemeAttributes(
            changes.phonemeAttributes,
            path .. ".phonemeAttributes"
        )
    end
    if next(attributes) ~= nil then
        mapped.attributes = attributes
    end
    if next(mapped) == nil then
        raiseBridgeError("INVALID_ARGUMENT", path .. " must change at least one phoneme property")
    end
    local prepared = prepareNoteChanges(note, mapped, path)
    local candidate = note:clone()
    applyPreparedNoteChanges(candidate, prepared, path)
    verifyPhonemePostconditions(candidate, prepared, path, "preflight")
    return prepared
end

local function createNoteFromInput(input, path)
    input = requireObject(input, path)
    local note = SV:create("Note")
    note:setTimeRange(
        requireInteger(input.onset, path .. ".onset", 0),
        requireInteger(input.duration, path .. ".duration", 1)
    )
    note:setPitch(requireInteger(input.pitch, path .. ".pitch", 0, 127))
    note:setLyrics(optionalString(input.lyrics, path .. ".lyrics", true) or "la")
    if isProvided(input.phonemes) then
        note:setPhonemes(requireString(input.phonemes, path .. ".phonemes", true))
    end
    if isProvided(input.detune) then
        note:setDetune(requireFiniteNumber(input.detune, path .. ".detune"))
    end
    if isProvided(input.languageOverride) then
        note:setLanguageOverride(HOST_2_3.requireNoteLanguageOverride(
            input.languageOverride,
            path .. ".languageOverride"
        ))
    end
    if isProvided(input.musicalType) then
        local musicalType = requireString(input.musicalType, path .. ".musicalType", false)
        if musicalType ~= "sing" and musicalType ~= "rap" then
            raiseBridgeError("INVALID_ARGUMENT", path .. ".musicalType must be sing or rap")
        end
        note:setMusicalType(musicalType)
    end
    if isProvided(input.pitchAutoMode) then
        applyPitchAutoMode(
            note,
            requireBoolean(input.pitchAutoMode, path .. ".pitchAutoMode"),
            path .. ".pitchAutoMode"
        )
    end
    if isProvided(input.rapAccent) then
        local rapAccent = requireString(input.rapAccent, path .. ".rapAccent", true)
        if rapAccent ~= "" and not rapAccent:match("^[1-5]$") then
            raiseBridgeError("INVALID_ARGUMENT", path .. ".rapAccent must be empty or 1..5")
        end
        note:setRapAccent(rapAccent)
    end
    if isProvided(input.attributes) then
        note:setAttributes(requireObject(input.attributes, path .. ".attributes"))
    end
    return note
end

local function preparePitchControlInput(input, path, expectedKind)
    input = requireObject(input, path)
    local kind = expectedKind or requireString(input.kind, path .. ".kind", false)
    if kind ~= "point" and kind ~= "curve" then
        raiseBridgeError("INVALID_ARGUMENT", path .. ".kind must be point or curve")
    end
    local prepared = {
        kind = kind,
        position = requireInteger(input.position, path .. ".position", 0),
        pitch = requireFiniteNumber(input.pitch, path .. ".pitch", -127, 127)
    }
    if kind == "curve" then
        local rawPoints = requireArray(input.points, path .. ".points", 0, 10000)
        local points = {}
        for pointIndex = 1, #rawPoints do
            local point = requireObject(rawPoints[pointIndex], path .. ".points[" .. pointIndex .. "]")
            points[#points + 1] = {
                requireInteger(point.offset, path .. ".points[" .. pointIndex .. "].offset"),
                requireFiniteNumber(point.value, path .. ".points[" .. pointIndex .. "].value", -127, 127)
            }
        end
        table.sort(points, function(left, right)
            return left[1] < right[1]
        end)
        prepared.points = points
    elseif isProvided(input.points) then
        raiseBridgeError("INVALID_ARGUMENT", path .. ".points is only valid for curve controls")
    end
    return prepared
end

local function createPitchControl(prepared)
    local objectType = prepared.kind == "curve" and "PitchControlCurve" or "PitchControlPoint"
    local control = SV:create(objectType)
    control:setPosition(prepared.position)
    control:setPitch(prepared.pitch)
    if prepared.kind == "curve" then
        control:setPoints(prepared.points)
    end
    return control
end

local function applyPitchControlChanges(control, changes, kind, path)
    changes = requireObject(changes, path)
    local supported = {
        position = true,
        pitch = true,
        points = kind == "curve"
    }
    for key, _value in pairs(changes) do
        if not supported[key] then
            raiseBridgeError("INVALID_ARGUMENT", path .. " contains an unsupported field", {
                field = key
            })
        end
    end
    local prepared = {}
    if isProvided(changes.position) then
        prepared.position = requireInteger(changes.position, path .. ".position", 0)
    end
    if isProvided(changes.pitch) then
        prepared.pitch = requireFiniteNumber(changes.pitch, path .. ".pitch", -127, 127)
    end
    if isProvided(changes.points) then
        local rawPoints = requireArray(changes.points, path .. ".points", 0, 10000)
        local points = {}
        for pointIndex = 1, #rawPoints do
            local point = requireObject(rawPoints[pointIndex], path .. ".points[" .. pointIndex .. "]")
            points[#points + 1] = {
                requireInteger(point.offset, path .. ".points[" .. pointIndex .. "].offset"),
                requireFiniteNumber(point.value, path .. ".points[" .. pointIndex .. "].value", -127, 127)
            }
        end
        table.sort(points, function(left, right)
            return left[1] < right[1]
        end)
        prepared.points = points
    end
    if next(prepared) == nil then
        raiseBridgeError("INVALID_ARGUMENT", path .. " must change at least one field")
    end

    local function apply(target)
        if prepared.position ~= nil then
            target:setPosition(prepared.position)
        end
        if prepared.pitch ~= nil then
            target:setPitch(prepared.pitch)
        end
        if prepared.points ~= nil then
            target:setPoints(prepared.points)
        end
    end
    local candidate = control:clone()
    local ok, validationError = pcall(function()
        apply(candidate)
    end)
    if not ok then
        raiseBridgeError("INVALID_ARGUMENT", "SynthV rejected the requested pitch-control changes", {
            cause = tostring(validationError)
        })
    end
    return apply
end

local function getNavigation(viewName)
    local view
    if viewName == "mainEditor" then
        view = SV:getMainEditor()
    elseif viewName == "arrangement" then
        view = SV:getArrangement()
    else
        raiseBridgeError("INVALID_ARGUMENT", "view must be mainEditor or arrangement")
    end
    local navigation = safeCall(function()
        return view:getNavigation()
    end, nil)
    if not navigation then
        raiseBridgeError("UNSUPPORTED_HOST_CAPABILITY", "This SynthV host does not expose editor navigation", {
            capability = viewName .. ".getNavigation"
        })
    end
    return navigation
end

local function serializeNavigation(viewName, navigation)
    return {
        view = viewName,
        timeViewRange = sanitizeForJson(navigation:getTimeViewRange()),
        valueViewRange = sanitizeForJson(navigation:getValueViewRange()),
        timePixelsPerBlick = navigation:getTimePxPerUnit(),
        valuePixelsPerUnit = navigation:getValuePxPerUnit()
    }
end

local RETAKE_IDS_KEY = "synthv-agent-bridge.retakeIds"

local function getTrackedRetakeIds(retakes)
    local raw = safeCall(function()
        return retakes:getScriptData(RETAKE_IDS_KEY)
    end, nil)
    local result = json.array()
    if type(raw) == "table" then
        for index = 1, #raw do
            if type(raw[index]) == "number" then
                result[#result + 1] = raw[index]
            end
        end
    end
    return result
end

local function hasTrackedRetakeId(ids, takeId)
    if takeId == 0 then
        return true
    end
    for index = 1, #ids do
        if ids[index] == takeId then
            return true
        end
    end
    return false
end

local function resolveRetakeNote(payload, requireFingerprint)
    local project, track, trackIndex, reference, group, groupIndex = resolveGroup(payload)
    local noteIndex = requireInteger(payload.noteIndex, "noteIndex", 1, group:getNumNotes())
    local note
    if requireFingerprint then
        note = validateFingerprint(
            group,
            noteIndex,
            requireString(payload.fingerprint, "fingerprint", false)
        )
    else
        note = group:getNote(noteIndex)
    end
    local retakes = note:getRetakes()
    return project, track, trackIndex, reference, group, groupIndex, note, noteIndex, retakes
end

local function serializeRetakes(group, note, noteIndex, retakes)
    return {
        noteIndex = noteIndex,
        noteFingerprint = makeNoteFingerprint(group:getUUID(), noteIndex, note),
        takeCount = retakes:getNumTakes(),
        trackedTakeIds = getTrackedRetakeIds(retakes),
        defaultTakeId = 0
    }
end

local SCRIPT_DATA_PREFIX = "synthv-agent-bridge."

local function registerSelectionObservers()
    if runtimeState.selectionObserversRegistered then
        return
    end
    local function attach(selection, source)
        if not selection then return end
        safeCall(function()
            selection:registerSelectionCallback(function(selectionType, isSelected)
                runtimeState.selectionRevision = runtimeState.selectionRevision + 1
                runtimeState.latestSelectionEvent = {
                    source = source,
                    event = "selection",
                    selectionType = selectionType,
                    selected = isSelected,
                    revision = runtimeState.selectionRevision
                }
            end)
        end)
        safeCall(function()
            selection:registerClearCallback(function(selectionType)
                runtimeState.selectionRevision = runtimeState.selectionRevision + 1
                runtimeState.latestSelectionEvent = {
                    source = source,
                    event = "clear",
                    selectionType = selectionType,
                    revision = runtimeState.selectionRevision
                }
            end)
        end)
    end
    attach(SV:getMainEditor():getSelection(), "pianoRoll")
    attach(SV:getArrangement():getSelection(), "arrangement")
    runtimeState.selectionObserversRegistered = true
end

local function resolveScriptDataObject(payload)
    local objectType = requireString(payload.objectType, "objectType", false)
    local writing = payload.operation == "set" or payload.operation == "remove"
    if objectType == "project" then
        local project = getProject()
        return project, project, {}
    elseif objectType == "timeAxis" then
        local project = getProject()
        return project, project:getTimeAxis(), {}
    elseif objectType == "track" or objectType == "mixer" then
        local project, track, trackIndex = resolveTrack(payload)
        local trackFingerprint = optionalString(payload.trackFingerprint, "trackFingerprint", false)
        if writing and not trackFingerprint then
            raiseBridgeError("INVALID_ARGUMENT", "trackFingerprint is required for metadata writes")
        end
        validateTrackFingerprint(
            track,
            trackFingerprint,
            trackIndex
        )
        return project, objectType == "mixer" and track:getMixer() or track, {
            trackIndex = trackIndex
        }
    elseif objectType == "group" or objectType == "reference" then
        local project, _track, trackIndex, reference, group, groupIndex = resolveReference(payload)
        local referenceFingerprint =
            optionalString(payload.referenceFingerprint, "referenceFingerprint", false)
        if writing and objectType == "reference" and not referenceFingerprint then
            raiseBridgeError("INVALID_ARGUMENT", "referenceFingerprint is required for metadata writes")
        end
        if writing and objectType == "group" and not isProvided(payload.groupUuid) then
            raiseBridgeError("INVALID_ARGUMENT", "groupUuid is required for metadata writes")
        end
        validateReferenceFingerprint(
            reference,
            referenceFingerprint,
            trackIndex,
            groupIndex
        )
        if objectType == "group" and not group then
            raiseBridgeError("INSTRUMENTAL_GROUP", "Instrumental references have no note-group object")
        end
        return project, objectType == "reference" and reference or group, {
            trackIndex = trackIndex,
            groupIndex = groupIndex,
            groupUuid = group and group:getUUID() or JSON_NULL
        }
    elseif objectType == "note" or objectType == "retakes" then
        local requireFingerprint = objectType == "note" or writing or isProvided(payload.fingerprint)
        local project, _track, trackIndex, _reference, group, groupIndex, note, noteIndex, retakes =
            resolveRetakeNote(payload, requireFingerprint)
        return project, objectType == "retakes" and retakes or note, {
            trackIndex = trackIndex,
            groupIndex = groupIndex,
            groupUuid = group:getUUID(),
            noteIndex = noteIndex
        }
    elseif objectType == "automation" then
        local project, _track, trackIndex, _reference, group, groupIndex = resolveGroup(payload)
        local parameter = requireString(payload.parameter, "parameter", false)
        local automation, serialized = serializeAutomation(group, parameter)
        if writing and not isProvided(payload.expectedFingerprint) then
            raiseBridgeError("INVALID_ARGUMENT", "expectedFingerprint is required for metadata writes")
        end
        validateExpectedFingerprint(
            serialized.fingerprint,
            optionalString(payload.expectedFingerprint, "expectedFingerprint", false),
            "STALE_AUTOMATION",
            "The automation curve changed after it was read"
        )
        return project, automation, {
            trackIndex = trackIndex,
            groupIndex = groupIndex,
            groupUuid = group:getUUID(),
            parameter = automation:getType()
        }
    elseif objectType == "pitchControl" then
        if writing and not isProvided(payload.fingerprint) then
            raiseBridgeError("INVALID_ARGUMENT", "fingerprint is required for metadata writes")
        end
        local project, _track, trackIndex, _reference, group, groupIndex, control, controlIndex =
            resolvePitchControl(payload)
        return project, control, {
            trackIndex = trackIndex,
            groupIndex = groupIndex,
            groupUuid = group:getUUID(),
            pitchControlIndex = controlIndex
        }
    end
    raiseBridgeError(
        "INVALID_ARGUMENT",
        "objectType must be project, timeAxis, track, mixer, group, reference, note, retakes, automation, or pitchControl"
    )
end

local PROJECT_WRITE_ACTIONS = nil
local handlers = {}
local reloadRequested = nil

local function resolveReloadScriptFile()
    local install = readJson(INSTALL_FILE)
    if isObject(install)
        and install.schemaVersion == 2
        and type(install.scriptFile) == "string" then
        local scriptFile = install.scriptFile
        if scriptFile:match("[/\\]SynthVAgentBridge%.lua$") and fileExists(scriptFile) then
            return scriptFile
        end
    end
    if type(RUNNING_SCRIPT_FILE) == "string"
        and RUNNING_SCRIPT_FILE ~= ""
        and RUNNING_SCRIPT_FILE:match("[/\\]SynthVAgentBridge%.lua$")
        and fileExists(RUNNING_SCRIPT_FILE)
    then
        return RUNNING_SCRIPT_FILE
    end
    return nil
end

local function prepareHotReload()
    if reloadRequested ~= nil then
        return reloadRequested
    end
    local scriptFile = resolveReloadScriptFile()
    if scriptFile == nil then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            "No verified installed Bridge script path is available; run the installer again"
        )
    end
    if type(loadfile) ~= "function" then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            "The SynthV Lua host does not expose loadfile()"
        )
    end
    local loader, loadError = loadfile(scriptFile)
    if not loader then
        raiseBridgeError("RELOAD_FAILED", "The installed Bridge script could not be compiled", {
            cause = tostring(loadError)
        })
    end
    reloadRequested = {
        loader = loader,
        scriptFile = scriptFile
    }
    return reloadRequested
end

function handlers.ping(_payload)
    return {
        bridgeVersion = BRIDGE_VERSION,
        executorBuildId = EXECUTOR_BUILD_ID,
        protocolVersion = PROTOCOL_VERSION,
        sessionToken = SESSION_TOKEN,
        projectFile = currentProjectFile(),
        timestamp = isoTimestamp()
    }
end

function handlers.reload_bridge(payload)
    payload = requireObject(payload, "payload")
    for key, _value in pairs(payload) do
        raiseBridgeError("INVALID_ARGUMENT", "reload_bridge does not accept payload fields", {
            field = key
        })
    end
    local request = prepareHotReload()
    return {
        reloading = true,
        bridgeVersion = BRIDGE_VERSION,
        executorBuildId = EXECUTOR_BUILD_ID,
        sessionToken = SESSION_TOKEN,
        scriptFile = request.scriptFile
    }
end

function handlers.get_host_info(_payload)
    return {
        bridgeVersion = BRIDGE_VERSION,
        executorBuildId = EXECUTOR_BUILD_ID,
        protocolVersion = PROTOCOL_VERSION,
        host = copyHostInfo(),
        projectFile = currentProjectFile(),
        ipcDirectory = IPC_DIRECTORY
    }
end

function handlers.host_clipboard(payload)
    payload = requireObject(payload, "payload")
    local operation = requireString(payload.operation, "operation", false)
    if operation == "read" then
        return {
            operation = operation,
            text = SV:getHostClipboard()
        }
    elseif operation == "write" then
        local text = requireString(payload.text, "text", true)
        SV:setHostClipboard(text)
        return {
            operation = operation,
            characterCount = #text
        }
    end
    raiseBridgeError("INVALID_ARGUMENT", "operation must be read or write")
end

function handlers.show_dialog(payload)
    payload = requireObject(payload, "payload")
    local kind = requireString(payload.kind, "kind", false)
    local result
    if kind == "custom" then
        result = SV:showCustomDialog(requireObject(payload.form, "form"))
    else
        local title = requireString(payload.title, "title", true)
        local message = requireString(payload.message, "message", true)
        if kind == "message" then
            SV:showMessageBox(title, message)
            result = true
        elseif kind == "input" then
            result = SV:showInputBox(
                title,
                message,
                optionalString(payload.defaultText, "defaultText", true) or ""
            )
        elseif kind == "okCancel" then
            result = SV:showOkCancelBox(title, message)
        elseif kind == "yesNoCancel" then
            result = SV:showYesNoCancelBox(title, message)
        else
            raiseBridgeError(
                "INVALID_ARGUMENT",
                "kind must be message, input, okCancel, yesNoCancel, or custom"
            )
        end
    end
    return {
        kind = kind,
        result = sanitizeForJson(result)
    }
end

function handlers.convert_pitch(payload)
    payload = requireObject(payload, "payload")
    local supplied = 0
    local pitch
    local frequency
    if isProvided(payload.pitch) then
        supplied = supplied + 1
        pitch = requireFiniteNumber(payload.pitch, "pitch")
        -- SynthV 2.2.1 on Windows does not expose the documented
        -- pitch2freq method to Lua, although freq2Pitch is available.
        -- Prefer either host spelling when present and use the exact
        -- equal-temperament inverse as a compatibility fallback.
        frequency = safeCall(function()
            return SV:pitch2freq(pitch)
        end, nil)
        if frequency == nil then
            frequency = safeCall(function()
                return SV:pitch2Freq(pitch)
            end, nil)
        end
        if frequency == nil then
            frequency = 440 * (2 ^ ((pitch - 69) / 12))
        end
    end
    if isProvided(payload.frequency) then
        supplied = supplied + 1
        frequency = requireFiniteNumber(payload.frequency, "frequency", 0.000001)
        pitch = SV:freq2Pitch(frequency)
    end
    if supplied ~= 1 then
        raiseBridgeError("INVALID_ARGUMENT", "Supply exactly one of pitch or frequency")
    end
    return {
        pitch = pitch,
        frequency = frequency,
        nearestMidiPitch = math.floor(pitch + 0.5),
        blackKey = SV:blackKey(math.floor(pitch + 0.5))
    }
end

function handlers.get_project_info(_payload)
    local project = getProject()
    local timeAxis = project:getTimeAxis()
    local playback = SV:getPlayback()
    local mainEditor = SV:getMainEditor()
    local currentTrack = safeCall(function()
        return mainEditor:getCurrentTrack()
    end, nil)
    local currentReference = safeCall(function()
        return mainEditor:getCurrentGroup()
    end, nil)
    local currentGroup = locateReference(currentReference)

    local tempoMark = safeCall(function()
        return timeAxis:getTempoMarkAt(0)
    end, nil)
    local measureMark = safeCall(function()
        return timeAxis:getMeasureMarkAtBlick(0)
    end, nil)

    local result = {
        fileName = project:getFileName() or "",
        durationBlicks = project:getDuration(),
        durationSeconds = timeAxis:getSecondsFromBlick(project:getDuration()),
        trackCount = project:getNumTracks(),
        quarterBlicks = SV.QUARTER,
        host = copyHostInfo(),
        playback = {
            status = playback:getStatus(),
            playheadSeconds = playback:getPlayhead()
        },
        currentEditor = {
            trackIndex = currentTrack and safeCall(function()
                return currentTrack:getIndexInParent()
            end, nil) or nil,
            group = currentGroup
        }
    }

    if tempoMark then
        result.tempoAtStart = {
            position = tempoMark.position or 0,
            bpm = tempoMark.bpm
        }
    end
    if measureMark then
        result.measureAtStart = {
            position = measureMark.position or 0,
            measure = measureMark.measure,
            numerator = measureMark.numerator,
            denominator = measureMark.denominator
        }
    end
    return result
end

function handlers.get_time_axis(payload)
    payload = requireObject(payload or {}, "payload")
    local project = getProject()
    local result = serializeTimeAxis(project:getTimeAxis())
    local tempoOffset = optionalInteger(payload.tempoOffset, "tempoOffset", 0, nil, 0)
    local tempoLimit = optionalInteger(payload.tempoLimit, "tempoLimit", 1, 1000, 128)
    local measureOffset = optionalInteger(payload.measureOffset, "measureOffset", 0, nil, 0)
    local measureLimit = optionalInteger(payload.measureLimit, "measureLimit", 1, 1000, 128)
    local tempoMarks, returnedTempoMarkCount, tempoHasMore =
        pageArray(result.tempoMarks, tempoOffset, tempoLimit)
    local measureMarks, returnedMeasureMarkCount, measureHasMore =
        pageArray(result.measureMarks, measureOffset, measureLimit)
    result.tempoMarks = tempoMarks
    result.measureMarks = measureMarks
    result.returnedTempoMarkOffset = tempoOffset
    result.returnedTempoMarkCount = returnedTempoMarkCount
    result.returnedMeasureMarkOffset = measureOffset
    result.returnedMeasureMarkCount = returnedMeasureMarkCount
    result.hasMore = tempoHasMore or measureHasMore
    result.page = {
        tempoOffset = tempoOffset,
        tempoLimit = tempoLimit,
        returnedTempoMarkCount = returnedTempoMarkCount,
        nextTempoOffset = tempoHasMore
            and tempoOffset + returnedTempoMarkCount
            or JSON_NULL,
        measureOffset = measureOffset,
        measureLimit = measureLimit,
        returnedMeasureMarkCount = returnedMeasureMarkCount,
        nextMeasureOffset = measureHasMore
            and measureOffset + returnedMeasureMarkCount
            or JSON_NULL
    }
    result.projectFile = project:getFileName() or ""
    result.projectDurationBlicks = project:getDuration()
    result.projectDurationSeconds = project:getTimeAxis():getSecondsFromBlick(project:getDuration())
    return result
end

function handlers.convert_time(payload)
    payload = requireObject(payload, "payload")
    local project = getProject()
    local timeAxis = project:getTimeAxis()
    local supplied = 0
    local blicks = nil

    if isProvided(payload.blicks) then
        supplied = supplied + 1
        blicks = requireInteger(payload.blicks, "blicks", 0)
    end
    if isProvided(payload.quarters) then
        supplied = supplied + 1
        local quarters = requireFiniteNumber(payload.quarters, "quarters", 0)
        blicks = math.floor(quarters * SV.QUARTER + 0.5)
    end
    if isProvided(payload.seconds) then
        supplied = supplied + 1
        local seconds = requireFiniteNumber(payload.seconds, "seconds", 0)
        blicks = timeAxis:getBlickFromSeconds(seconds)
    end
    if supplied ~= 1 then
        raiseBridgeError("INVALID_ARGUMENT", "Supply exactly one of blicks, quarters, or seconds")
    end

    local tempoMark = timeAxis:getTempoMarkAt(blicks)
    local measureMark = timeAxis:getMeasureMarkAtBlick(blicks)
    local result = {
        blicks = blicks,
        quarters = SV:blick2Quarter(blicks),
        seconds = timeAxis:getSecondsFromBlick(blicks),
        measure = timeAxis:getMeasureAt(blicks),
        effectiveTempo = sanitizeForJson(tempoMark),
        effectiveMeasure = sanitizeForJson(measureMark)
    }
    if isProvided(payload.roundInterval) then
        local interval = requireInteger(payload.roundInterval, "roundInterval", 1)
        result.roundInterval = interval
        result.roundedBlicks = SV:blickRoundTo(blicks, interval)
        result.intervalIndex = SV:blickRoundDiv(blicks, interval)
    end
    return result
end

function handlers.set_time_axis(payload)
    payload = requireObject(payload, "payload")
    local project = getProject()
    local timeAxis = project:getTimeAxis()
    local before = serializeTimeAxis(timeAxis)
    local expectedFingerprint = optionalString(payload.expectedFingerprint, "expectedFingerprint", false)
    validateExpectedFingerprint(
        before.fingerprint,
        expectedFingerprint,
        "STALE_TIME_AXIS",
        "The tempo or time-signature map changed after it was read"
    )

    local tempoMarks = isProvided(payload.tempoMarks)
        and requireArray(payload.tempoMarks, "tempoMarks", 0, 1000) or json.array()
    local removeTempoPositions = isProvided(payload.removeTempoPositions)
        and requireArray(payload.removeTempoPositions, "removeTempoPositions", 0, 1000) or json.array()
    local measureMarks = isProvided(payload.measureMarks)
        and requireArray(payload.measureMarks, "measureMarks", 0, 1000) or json.array()
    local removeMeasurePositions = isProvided(payload.removeMeasurePositions)
        and requireArray(payload.removeMeasurePositions, "removeMeasurePositions", 0, 1000) or json.array()

    if #tempoMarks + #removeTempoPositions + #measureMarks + #removeMeasurePositions == 0 then
        raiseBridgeError("INVALID_ARGUMENT", "At least one time-axis operation must be supplied")
    end

    local preparedTempoMarks = {}
    local tempoAdditionsByPosition = {}
    for index = 1, #tempoMarks do
        local mark = requireObject(tempoMarks[index], "tempoMarks[" .. index .. "]")
        local preparedMark = {
            position = requireInteger(mark.position, "tempoMarks[" .. index .. "].position", 0),
            bpm = requireFiniteNumber(mark.bpm, "tempoMarks[" .. index .. "].bpm", 1, 1000)
        }
        if tempoAdditionsByPosition[preparedMark.position] then
            raiseBridgeError(
                "INVALID_ARGUMENT",
                "tempoMarks contains the same position more than once",
                { position = preparedMark.position }
            )
        end
        tempoAdditionsByPosition[preparedMark.position] = preparedMark
        preparedTempoMarks[#preparedTempoMarks + 1] = preparedMark
    end

    local preparedRemoveTempoPositions = {}
    local tempoRemovalsByPosition = {}
    for index = 1, #removeTempoPositions do
        local position =
            requireInteger(removeTempoPositions[index], "removeTempoPositions[" .. index .. "]", 0)
        if tempoRemovalsByPosition[position] then
            raiseBridgeError(
                "INVALID_ARGUMENT",
                "removeTempoPositions contains the same position more than once",
                { position = position }
            )
        end
        tempoRemovalsByPosition[position] = true
        preparedRemoveTempoPositions[#preparedRemoveTempoPositions + 1] = position
    end

    local allowedDenominators = {
        [1] = true,
        [2] = true,
        [4] = true,
        [8] = true,
        [16] = true,
        [32] = true,
        [64] = true
    }
    local preparedMeasureMarks = {}
    local measureAdditionsByPosition = {}
    for index = 1, #measureMarks do
        local mark = requireObject(measureMarks[index], "measureMarks[" .. index .. "]")
        local denominator = requireInteger(mark.denominator, "measureMarks[" .. index .. "].denominator", 1, 64)
        if not allowedDenominators[denominator] then
            raiseBridgeError("INVALID_ARGUMENT", "Time-signature denominator must be a power of two from 1 to 64")
        end
        local preparedMark = {
            measure = requireInteger(mark.measure, "measureMarks[" .. index .. "].measure", 0),
            numerator = requireInteger(mark.numerator, "measureMarks[" .. index .. "].numerator", 1, 32),
            denominator = denominator
        }
        if measureAdditionsByPosition[preparedMark.measure] then
            raiseBridgeError(
                "INVALID_ARGUMENT",
                "measureMarks contains the same measure more than once",
                { measure = preparedMark.measure }
            )
        end
        measureAdditionsByPosition[preparedMark.measure] = preparedMark
        preparedMeasureMarks[#preparedMeasureMarks + 1] = preparedMark
    end

    local preparedRemoveMeasurePositions = {}
    local measureRemovalsByPosition = {}
    for index = 1, #removeMeasurePositions do
        local measure =
            requireInteger(removeMeasurePositions[index], "removeMeasurePositions[" .. index .. "]", 0)
        if measureRemovalsByPosition[measure] then
            raiseBridgeError(
                "INVALID_ARGUMENT",
                "removeMeasurePositions contains the same measure more than once",
                { measure = measure }
            )
        end
        measureRemovalsByPosition[measure] = true
        preparedRemoveMeasurePositions[#preparedRemoveMeasurePositions + 1] = measure
    end

    if tempoRemovalsByPosition[0] and not tempoAdditionsByPosition[0] then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "The initial tempo mark can only be removed when a replacement at position 0 is supplied"
        )
    end
    if measureRemovalsByPosition[0] and not measureAdditionsByPosition[0] then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "The initial time-signature mark can only be removed when a replacement at measure 0 is supplied"
        )
    end

    local function applyOperations(target)
        for index = 1, #preparedRemoveTempoPositions do
            target:removeTempoMark(preparedRemoveTempoPositions[index])
        end
        for index = 1, #preparedRemoveMeasurePositions do
            target:removeMeasureMark(preparedRemoveMeasurePositions[index])
        end
        for index = 1, #preparedTempoMarks do
            local mark = preparedTempoMarks[index]
            -- SynthV 2.2.1 can silently keep the old value when addTempoMark
            -- targets an occupied position, despite the public API describing
            -- this operation as an update. Remove first for deterministic
            -- replacement semantics.
            target:removeTempoMark(mark.position)
            target:addTempoMark(mark.position, mark.bpm)
        end
        for index = 1, #preparedMeasureMarks do
            local mark = preparedMeasureMarks[index]
            target:removeMeasureMark(mark.measure)
            target:addMeasureMark(mark.measure, mark.numerator, mark.denominator)
        end
    end

    local function assertPostconditions(serialized, errorCode, phase)
        local temposByPosition = {}
        for index = 1, #serialized.tempoMarks do
            local mark = serialized.tempoMarks[index]
            temposByPosition[mark.position] = mark
        end
        local measuresByPosition = {}
        for index = 1, #serialized.measureMarks do
            local mark = serialized.measureMarks[index]
            measuresByPosition[mark.measure] = mark
        end

        for position, expected in pairs(tempoAdditionsByPosition) do
            local actual = temposByPosition[position]
            if not actual or math.abs(actual.bpm - expected.bpm) > 0.000001 then
                raiseBridgeError(
                    errorCode,
                    "SynthV did not apply the requested tempo mark",
                    {
                        phase = phase,
                        position = position,
                        expectedBpm = expected.bpm,
                        actualBpm = actual and actual.bpm or JSON_NULL
                    }
                )
            end
        end
        for position, _value in pairs(tempoRemovalsByPosition) do
            if not tempoAdditionsByPosition[position] and temposByPosition[position] then
                raiseBridgeError(
                    errorCode,
                    "SynthV did not remove the requested tempo mark",
                    { phase = phase, position = position }
                )
            end
        end
        for measure, expected in pairs(measureAdditionsByPosition) do
            local actual = measuresByPosition[measure]
            if not actual or
                actual.numerator ~= expected.numerator or
                actual.denominator ~= expected.denominator then
                raiseBridgeError(
                    errorCode,
                    "SynthV did not apply the requested time-signature mark",
                    {
                        phase = phase,
                        measure = measure,
                        expectedNumerator = expected.numerator,
                        expectedDenominator = expected.denominator,
                        actualNumerator = actual and actual.numerator or JSON_NULL,
                        actualDenominator = actual and actual.denominator or JSON_NULL
                    }
                )
            end
        end
        for measure, _value in pairs(measureRemovalsByPosition) do
            if not measureAdditionsByPosition[measure] and measuresByPosition[measure] then
                raiseBridgeError(
                    errorCode,
                    "SynthV did not remove the requested time-signature mark",
                    { phase = phase, measure = measure }
                )
            end
        end
    end

    local candidate = timeAxis:clone()
    local candidateResult = nil
    local valid, validationError = pcall(function()
        applyOperations(candidate)
        candidateResult = serializeTimeAxis(candidate)
        assertPostconditions(candidateResult, "INVALID_ARGUMENT", "validation")
    end)
    if not valid then
        if type(validationError) == "table" and getmetatable(validationError) == BRIDGE_ERROR_MT then
            error(validationError, 0)
        end
        raiseBridgeError("INVALID_ARGUMENT", "SynthV rejected the requested time-axis edits", {
            cause = tostring(validationError)
        })
    end

    if candidateResult.fingerprint == before.fingerprint then
        before.appliedOperationCount = 0
        before.changedCount = 0
        before.alreadySatisfied = true
        before.undoRecordCount = 0
        before.verified = true
        return before
    end

    createUndoRecord(project)
    applyOperations(timeAxis)
    local result = serializeTimeAxis(timeAxis)
    assertPostconditions(result, "HOST_POSTCONDITION_FAILED", "project")
    result.appliedOperationCount =
        #preparedTempoMarks + #preparedRemoveTempoPositions +
        #preparedMeasureMarks + #preparedRemoveMeasurePositions
    result.verified = true
    return result
end

function handlers.list_tracks(payload)
    payload = requireObject(payload or {}, "payload")
    local project = getProject()
    local offset = optionalInteger(payload.offset, "offset", 0, nil, 0)
    local limit = optionalInteger(payload.limit, "limit", 1, 1000, 128)
    local trackCount = project:getNumTracks()
    local tracks = json.array()
    local firstIndex = math.min(trackCount + 1, offset + 1)
    local lastIndex = math.min(trackCount, offset + limit)
    for trackIndex = firstIndex, lastIndex do
        tracks[#tracks + 1] = serializeTrackSummary(project:getTrack(trackIndex), trackIndex)
    end
    return {
        trackCount = trackCount,
        tracks = tracks,
        returnedTrackOffset = offset,
        returnedTrackCount = #tracks,
        hasMore = lastIndex < trackCount,
        page = {
            offset = offset,
            limit = limit,
            returnedCount = #tracks,
            nextOffset = lastIndex < trackCount
                and offset + #tracks
                or JSON_NULL
        }
    }
end

function handlers.list_note_groups(payload)
    payload = requireObject(payload or {}, "payload")
    local project = getProject()
    local offset = optionalInteger(payload.offset, "offset", 0, nil, 0)
    local limit = optionalInteger(payload.limit, "limit", 1, 1000, 128)
    local groupCount = project:getNumNoteGroupsInLibrary()
    local groups = json.array()
    local firstIndex = math.min(groupCount + 1, offset + 1)
    local lastIndex = math.min(groupCount, offset + limit)
    for libraryIndex = firstIndex, lastIndex do
        groups[#groups + 1] =
            serializeLibraryGroup(project, project:getNoteGroup(libraryIndex), libraryIndex)
    end
    return {
        groupCount = groupCount,
        groups = groups,
        returnedGroupOffset = offset,
        returnedGroupCount = #groups,
        hasMore = lastIndex < groupCount,
        page = {
            offset = offset,
            limit = limit,
            returnedCount = #groups,
            nextOffset = lastIndex < groupCount
                and offset + #groups
                or JSON_NULL
        }
    }
end

function handlers.create_note_group(payload)
    payload = requireObject(payload, "payload")
    local project = getProject()
    local groupCountBefore = project:getNumNoteGroupsInLibrary()
    local groupUuidsBefore = {}
    for libraryIndex = 1, groupCountBefore do
        groupUuidsBefore[libraryIndex] = project:getNoteGroup(libraryIndex):getUUID()
    end
    local name = optionalString(payload.name, "name", false) or "New Group"
    local suggestedIndex = optionalInteger(
        payload.suggestedIndex,
        "suggestedIndex",
        1,
        project:getNumNoteGroupsInLibrary() + 1
    )
    local noteInputs = isProvided(payload.notes)
        and requireArray(payload.notes, "notes", 0, 512) or json.array()
    local group = SV:create("NoteGroup")
    group:setName(name)
    for noteIndex = 1, #noteInputs do
        group:addNote(createNoteFromInput(noteInputs[noteIndex], "notes[" .. noteIndex .. "]"))
    end

    createUndoRecord(project)
    local libraryIndex = project:addNoteGroup(group, suggestedIndex)
    if type(libraryIndex) ~= "number" then
        libraryIndex = group:getIndexInParent()
    end
    local groupCountAfter = project:getNumNoteGroupsInLibrary()
    if groupCountAfter ~= groupCountBefore + 1 then
        raiseUndoRequiredPostconditionError(
            "create_note_group",
            "SynthV did not add exactly one library Note Group",
            { libraryIndex = libraryIndex }
        )
    end
    local inserted = project:getNoteGroup(libraryIndex)
    if not inserted or inserted:getUUID() ~= group:getUUID() then
        raiseUndoRequiredPostconditionError(
            "create_note_group",
            "SynthV did not retain the created Note Group at the reported library index",
            { libraryIndex = libraryIndex }
        )
    end
    local beforeIndex = 1
    for observedIndex = 1, groupCountAfter do
        if observedIndex ~= libraryIndex then
            local observedUuid = project:getNoteGroup(observedIndex):getUUID()
            if observedUuid ~= groupUuidsBefore[beforeIndex] then
                raiseUndoRequiredPostconditionError(
                    "create_note_group",
                    "SynthV did not preserve library Note Group order after creation",
                    { libraryIndex = libraryIndex }
                )
            end
            beforeIndex = beforeIndex + 1
        end
    end
    local result = serializeLibraryGroup(project, inserted, libraryIndex)
    result.changedCount = 1
    result.undoRecordCount = 1
    result.verified = true
    return result
end

function handlers.clone_note_group(payload)
    payload = requireObject(payload, "payload")
    local project
    local sourceGroup
    local sourceDescription
    if isProvided(payload.trackIndex) then
        local _track
        local _reference
        local trackIndex
        local groupIndex
        project, _track, trackIndex, _reference, sourceGroup, groupIndex = resolveGroup(payload)
        sourceDescription = {
            trackIndex = trackIndex,
            groupIndex = groupIndex,
            groupUuid = sourceGroup:getUUID()
        }
    else
        local libraryIndex
        project, sourceGroup, libraryIndex = resolveLibraryGroup(payload)
        sourceDescription = {
            libraryIndex = libraryIndex,
            groupUuid = sourceGroup:getUUID()
        }
    end

    local cloned = sourceGroup:clone()
    local name = optionalString(payload.name, "name", false)
    if name then
        cloned:setName(name)
    end
    local suggestedIndex = optionalInteger(
        payload.suggestedIndex,
        "suggestedIndex",
        1,
        project:getNumNoteGroupsInLibrary() + 1
    )
    createUndoRecord(project)
    local libraryIndex = project:addNoteGroup(cloned, suggestedIndex)
    if type(libraryIndex) ~= "number" then
        libraryIndex = cloned:getIndexInParent()
    end
    local result = serializeLibraryGroup(project, cloned, libraryIndex)
    result.source = sourceDescription
    return result
end

function handlers.delete_note_group(payload)
    payload = requireObject(payload, "payload")
    local project, group, libraryIndex = resolveLibraryGroup(payload)
    local groupCountBefore = project:getNumNoteGroupsInLibrary()
    local groupUuidsBefore = {}
    for index = 1, groupCountBefore do
        groupUuidsBefore[index] = project:getNoteGroup(index):getUUID()
    end
    local deleted = serializeLibraryGroup(project, group, libraryIndex)
    createUndoRecord(project)
    project:removeNoteGroup(libraryIndex)
    local groupCountAfter = project:getNumNoteGroupsInLibrary()
    if groupCountAfter ~= groupCountBefore - 1 then
        raiseUndoRequiredPostconditionError(
            "delete_note_group",
            "SynthV did not remove exactly one library Note Group",
            { libraryIndex = libraryIndex }
        )
    end
    local expectedIndex = 1
    for observedIndex = 1, groupCountAfter do
        if expectedIndex == libraryIndex then
            expectedIndex = expectedIndex + 1
        end
        local observedUuid = project:getNoteGroup(observedIndex):getUUID()
        if observedUuid ~= groupUuidsBefore[expectedIndex] then
            raiseUndoRequiredPostconditionError(
                "delete_note_group",
                "SynthV did not preserve library Note Group order after deletion",
                { libraryIndex = libraryIndex }
            )
        end
        expectedIndex = expectedIndex + 1
    end
    return {
        deletedGroup = deleted,
        removedReferenceCount = deleted.referenceCount,
        groupCount = groupCountAfter,
        changedCount = 1,
        undoRecordCount = 1,
        verified = true
    }
end

function handlers.add_group_reference(payload)
    payload = requireObject(payload, "payload")
    local project, track, trackIndex = resolveTrack(payload)
    validateTrackFingerprint(
        track,
        optionalString(payload.trackFingerprint, "trackFingerprint", false),
        trackIndex
    )
    local _sameProject, group = resolveLibraryGroup({
        groupUuid = payload.targetGroupUuid,
        libraryIndex = payload.targetLibraryIndex,
        expectedFingerprint = payload.targetFingerprint
    })
    local reference = SV:create("NoteGroupReference")
    reference:setTarget(group)
    local timeOffset = optionalInteger(payload.timeOffset, "timeOffset", 0)
    local pitchOffset = optionalInteger(payload.pitchOffset, "pitchOffset", -127, 127)
    local muted = optionalBoolean(payload.muted, "muted")
    local voice = isProvided(payload.voice) and requireObject(payload.voice, "voice") or nil
    local timeRange = nil
    if isProvided(payload.timeRange) then
        local rawRange = requireObject(payload.timeRange, "timeRange")
        timeRange = {
            onset = requireInteger(rawRange.onset, "timeRange.onset", 0),
            duration = requireInteger(rawRange.duration, "timeRange.duration", 1)
        }
    end
    if timeOffset ~= nil then reference:setTimeOffset(timeOffset) end
    if pitchOffset ~= nil then reference:setPitchOffset(pitchOffset) end
    if muted ~= nil then reference:setMuted(muted) end
    local voicePlan = runtimeState.prepareReferenceVoice(reference, voice)
    if voicePlan then
        reference:setVoice(voicePlan.update)
        if not voicePlan.matches(safeCall(function() return reference:getVoice() end, nil)) then
            raiseBridgeError("HOST_POSTCONDITION_FAILED", "SynthV did not retain the new reference's voice properties")
        end
    end
    if timeRange ~= nil then reference:setTimeRange(timeRange.onset, timeRange.duration) end

    local groupCountBefore = track:getNumGroups()
    local referenceCountBefore = countGroupReferences(project, group)
    local expectedReferenceFingerprint = makeReferenceFingerprint(reference)
    createUndoRecord(project)
    local groupIndex = track:addGroupReference(reference)
    if type(groupIndex) ~= "number" then
        groupIndex = reference:getIndexInParent()
    end
    if track:getNumGroups() ~= groupCountBefore + 1 then
        raiseUndoRequiredPostconditionError(
            "add_group_reference",
            "SynthV did not add exactly one Group Reference",
            { trackIndex = trackIndex, groupIndex = groupIndex }
        )
    end
    local observedReference = track:getGroupReference(groupIndex)
    if not observedReference
        or observedReference:isInstrumental()
        or not observedReference:getTarget()
        or observedReference:getTarget():getUUID() ~= group:getUUID()
        or (voicePlan and not voicePlan.matches(safeCall(function() return observedReference:getVoice() end, nil)))
        or makeReferenceFingerprint(observedReference)
            ~= expectedReferenceFingerprint then
        raiseUndoRequiredPostconditionError(
            "add_group_reference",
            "SynthV did not retain the requested Group Reference",
            { trackIndex = trackIndex, groupIndex = groupIndex }
        )
    end
    if countGroupReferences(project, group) ~= referenceCountBefore + 1 then
        raiseUndoRequiredPostconditionError(
            "add_group_reference",
            "SynthV did not update the shared Note Group reference count",
            { trackIndex = trackIndex, groupIndex = groupIndex }
        )
    end
    return {
        trackIndex = trackIndex,
        group = serializeGroup(observedReference, groupIndex, 0, 0),
        track = serializeTrackSummary(track, trackIndex),
        changedCount = 1,
        undoRecordCount = 1,
        verified = true
    }
end

function handlers.clone_group_reference(payload)
    payload = requireObject(payload, "payload")
    return executeCommandPipeline({
        action = "clone_group_reference",
        freshRead = function()
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "freshRead.begin"
            )
            if isProvided(payload.deepCopy) then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "deepCopy is not accepted; use cloneIntent=linked or cloneIntent=isolated"
                )
            end
            local cloneIntent =
                requireString(payload.cloneIntent, "cloneIntent", false)
            if cloneIntent ~= "linked" and cloneIntent ~= "isolated" then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "cloneIntent must be linked or isolated"
                )
            end
            local project, _sourceTrack, sourceTrackIndex,
                sourceReference, sourceGroup, sourceGroupIndex =
                resolveGroup({
                    trackIndex = payload.sourceTrackIndex,
                    groupIndex = payload.sourceGroupIndex,
                    groupUuid = payload.sourceGroupUuid
                })
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "freshRead.sourceResolved"
            )
            validateReferenceFingerprint(
                sourceReference,
                optionalString(
                    payload.sourceReferenceFingerprint,
                    "sourceReferenceFingerprint",
                    false
                ),
                sourceTrackIndex,
                sourceGroupIndex
            )
            local _sameProject, targetTrack, targetTrackIndex = resolveTrack({
                trackIndex = payload.targetTrackIndex
            })
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "freshRead.targetResolved"
            )
            validateTrackFingerprint(
                targetTrack,
                optionalString(
                    payload.targetTrackFingerprint,
                    "targetTrackFingerprint",
                    false
                ),
                targetTrackIndex
            )
            local sourceSnapshot = nil
            if cloneIntent == "isolated" then
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "freshRead.sourceSnapshot.before"
                )
                sourceSnapshot =
                    snapshotCloneSourceGroup(
                        sourceGroup,
                        sourceReference,
                        "freshRead.sourceSnapshot"
                    )
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "freshRead.sourceSnapshot.after"
                )
            end
            return {
                project = project,
                sourceTrackIndex = sourceTrackIndex,
                sourceReference = sourceReference,
                sourceReferenceLocalFingerprint =
                    runtimeState.cloneReferenceLocalFingerprint(
                        sourceReference
                    ),
                sourceGroup = sourceGroup,
                sourceGroupUuid = sourceGroup:getUUID(),
                sourceGroupIndex = sourceGroupIndex,
                sourceReferenceCount = countGroupReferences(project, sourceGroup),
                sourceSnapshot = sourceSnapshot,
                targetTrack = targetTrack,
                targetTrackIndex = targetTrackIndex,
                targetGroupCountBefore = targetTrack:getNumGroups(),
                libraryCountBefore = project:getNumNoteGroupsInLibrary(),
                cloneIntent = cloneIntent
            }
        end,
        guard = function(state)
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "guard.begin"
            )
            if state.cloneIntent == "linked" and state.sourceReference:isMain() then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "A track main Group cannot be linked directly; use cloneIntent=isolated"
                )
            end
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "guard.after"
            )
        end,
        preflight = function(state)
            local targetGroup = state.sourceGroup
            local reference
            if state.cloneIntent == "linked" then
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "preflight.referenceClone.before"
                )
                reference = state.sourceReference:clone()
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "preflight.referenceClone.after"
                )
            else
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "preflight.groupClone.before"
                )
                targetGroup = state.sourceGroup:clone()
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "preflight.groupClone.after"
                )
                if targetGroup:getUUID() == state.sourceGroup:getUUID() then
                    raiseBridgeError(
                        "SHARED_GROUP_CLONE",
                        "SynthV did not assign a new UUID to the isolated Note Group"
                    )
                end
                local name = optionalString(payload.name, "name", false)
                if name then targetGroup:setName(name) end
                reference = SV:create("NoteGroupReference")
                reference:setTarget(targetGroup)
                reference:setTimeOffset(state.sourceReference:getTimeOffset())
                reference:setPitchOffset(state.sourceReference:getPitchOffset())
                reference:setMuted(state.sourceReference:isMuted())
                reference:setVoice(state.sourceReference:getVoice())
                local duration = state.sourceReference:getDuration()
                if duration > 0 then
                    reference:setTimeRange(
                        state.sourceReference:getOnset(),
                        duration
                    )
                end
            end
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "preflight.after"
            )
            return {
                changedCount = 1,
                targetGroup = targetGroup,
                targetGroupUuid = targetGroup:getUUID(),
                reference = reference
            }
        end,
        alreadySatisfied = function()
            raiseBridgeError(
                "INTERNAL_ERROR",
                "A clone command cannot be already satisfied"
            )
        end,
        mutate = function(state, plan)
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "mutate.begin"
            )
            if state.cloneIntent == "isolated" then
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "mutate.addNoteGroup.before"
                )
                plan.libraryIndex = state.project:addNoteGroup(plan.targetGroup)
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "mutate.addNoteGroup.after"
                )
                if type(plan.libraryIndex) ~= "number" then
                    plan.libraryIndex = state.libraryCountBefore + 1
                end
            end
            local targetTrackForInsertion = state.targetTrack
            if state.cloneIntent == "isolated" then
                local _project, freshTargetTrack =
                    resolveTrack({ trackIndex = state.targetTrackIndex })
                targetTrackForInsertion = freshTargetTrack
            end
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "mutate.addGroupReference.before"
            )
            plan.targetGroupIndex =
                targetTrackForInsertion:addGroupReference(plan.reference)
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "mutate.addGroupReference.after"
            )
            if type(plan.targetGroupIndex) ~= "number" then
                plan.targetGroupIndex = state.targetGroupCountBefore + 1
            end
        end,
        verify = function(state, plan)
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "verify.freshResolve.before"
            )
            local verifiedProject, _verifiedSourceTrack,
                _verifiedSourceTrackIndex, verifiedSourceReference,
                verifiedSourceGroup =
                resolveGroup({
                    trackIndex = state.sourceTrackIndex,
                    groupIndex = state.sourceGroupIndex,
                    groupUuid = state.sourceGroupUuid
                })
            local _sameProject, verifiedTargetTrack =
                resolveTrack({ trackIndex = state.targetTrackIndex })
            local inserted =
                verifiedTargetTrack:getGroupReference(plan.targetGroupIndex)
            local insertedGroup =
                inserted and not inserted:isInstrumental()
                    and inserted:getTarget()
                    or nil
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "verify.freshResolve.after"
            )
            local expectedSourceReferenceCount =
                state.sourceReferenceCount
                + (state.cloneIntent == "linked" and 1 or 0)
            local targetReferenceCount =
                insertedGroup
                    and countGroupReferences(verifiedProject, insertedGroup)
                    or 0
            local expectedTargetReferenceCount =
                state.cloneIntent == "linked"
                    and expectedSourceReferenceCount
                    or 1
            local verifiedLibraryIndex = nil
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "verify.postconditions.before"
            )
            local postconditionFailed = insertedGroup == nil
            if not postconditionFailed then
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "verify.targetAssociation.before"
                )
                postconditionFailed =
                    insertedGroup:getUUID() ~= plan.targetGroupUuid
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "verify.targetAssociation.after"
                )
            end
            if not postconditionFailed then
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "verify.sourceReferenceCount.before"
                )
                postconditionFailed =
                    countGroupReferences(
                        verifiedProject,
                        verifiedSourceGroup
                    )
                        ~= expectedSourceReferenceCount
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "verify.sourceReferenceCount.after"
                )
            end
            if not postconditionFailed then
                postconditionFailed =
                    targetReferenceCount ~= expectedTargetReferenceCount
            end
            if not postconditionFailed then
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "verify.referenceFingerprint.before"
                )
                postconditionFailed =
                    runtimeState.cloneReferenceLocalFingerprint(
                        verifiedSourceReference
                    ) ~= state.sourceReferenceLocalFingerprint
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "verify.referenceFingerprint.after"
                )
            end
            if not postconditionFailed
                and state.cloneIntent == "linked" then
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "verify.linkedOwnership.before"
                )
                postconditionFailed =
                    insertedGroup:getUUID() ~= state.sourceGroupUuid
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "verify.linkedOwnership.after"
                )
            end
            if not postconditionFailed
                and state.cloneIntent == "isolated" then
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "verify.isolatedOwnership.before"
                )
                postconditionFailed =
                    insertedGroup:getUUID() == state.sourceGroupUuid
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "verify.isolatedOwnership.after"
                )
            end
            if not postconditionFailed
                and state.cloneIntent == "isolated" then
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "verify.libraryAssociation.before"
                )
                for libraryIndex = 1,
                        verifiedProject:getNumNoteGroupsInLibrary() do
                    local libraryGroup =
                        verifiedProject:getNoteGroup(libraryIndex)
                    if libraryGroup
                        and libraryGroup:getUUID() == plan.targetGroupUuid then
                        verifiedLibraryIndex = libraryIndex
                        break
                    end
                end
                postconditionFailed =
                    verifiedLibraryIndex == nil
                    or verifiedLibraryIndex ~= plan.libraryIndex
                runtimeState.writeCrashBreadcrumb(
                    "clone_group_reference",
                    "verify.libraryAssociation.after"
                )
            end
            if postconditionFailed then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not preserve the requested clone ownership",
                    {
                        cloneIntent = state.cloneIntent,
                        targetTrackIndex = state.targetTrackIndex,
                        targetGroupIndex = plan.targetGroupIndex,
                        undoRequired = true
                    }
                )
            end
            runtimeState.writeCrashBreadcrumb(
                "clone_group_reference",
                "verify.postconditions.after"
            )
            return {
                cloneIntent = state.cloneIntent,
                linked = state.cloneIntent == "linked",
                sourceTrackIndex = state.sourceTrackIndex,
                sourceGroupIndex = state.sourceGroupIndex,
                sourceGroupUuid = state.sourceGroupUuid,
                sourceReferenceCount = expectedSourceReferenceCount,
                targetTrackIndex = state.targetTrackIndex,
                targetGroupIndex = plan.targetGroupIndex,
                targetGroupUuid = insertedGroup:getUUID(),
                targetReferenceCount = targetReferenceCount,
                targetAssociationVerified = true,
                sourceSnapshotCaptured =
                    state.cloneIntent == "isolated",
                sourceSnapshotVerified = false,
                sourceIsolationVerified =
                    state.cloneIntent == "isolated",
                sourceContentPostcondition =
                    state.cloneIntent == "isolated"
                        and "deferredToFreshRead"
                        or JSON_NULL,
                sourceContentReadAfterLink =
                    false,
                ownershipVerified = true,
                libraryIndex = verifiedLibraryIndex or JSON_NULL,
                group = {
                    groupIndex = plan.targetGroupIndex,
                    groupUuid = insertedGroup:getUUID(),
                    contentProjection = "deferred"
                }
            }
        end
    })
end

function handlers.get_track_notes(payload)
    requireObject(payload, "payload")
    local project, track, trackIndex = resolveTrack(payload)
    local groupCount = track:getNumGroups()
    local groupOffset = optionalInteger(payload.groupOffset, "groupOffset", 0, nil, 0)
    local groupLimit = optionalInteger(payload.groupLimit, "groupLimit", 1, 128, 1)
    local offset = optionalInteger(payload.offset, "offset", 0, nil, 0)
    local limit = optionalInteger(payload.limit, "limit", 1, 5000, 64)
    local requestedGroupIndex = optionalInteger(
        payload.groupIndex,
        "groupIndex",
        1,
        groupCount
    )
    local groups = json.array()
    local firstGroupIndex = requestedGroupIndex
        or math.min(groupCount + 1, groupOffset + 1)
    local lastGroupIndex = requestedGroupIndex
        or math.min(groupCount, groupOffset + groupLimit)
    for groupIndex = firstGroupIndex, lastGroupIndex do
        groups[#groups + 1] = serializeGroup(track:getGroupReference(groupIndex), groupIndex, offset, limit)
    end
    local groupHasMore = requestedGroupIndex == nil and lastGroupIndex < groupCount
    return {
        projectFile = project:getFileName() or "",
        trackIndex = trackIndex,
        track = serializeTrackSummary(track, trackIndex),
        groupCount = groupCount,
        returnedGroupOffset = requestedGroupIndex
            and requestedGroupIndex - 1
            or groupOffset,
        returnedGroupCount = #groups,
        hasMore = groupHasMore,
        page = {
            groupOffset = requestedGroupIndex
                and requestedGroupIndex - 1
                or groupOffset,
            groupLimit = requestedGroupIndex and 1 or groupLimit,
            returnedGroupCount = #groups,
            nextGroupOffset = groupHasMore
                and groupOffset + #groups
                or JSON_NULL,
            noteOffset = offset,
            noteLimit = limit
        },
        groups = groups
    }
end

local function resolveCurrentOrExplicitVoiceGroup(payload)
    if isProvided(payload.trackIndex) then
        return resolveGroup(payload)
    end
    if isProvided(payload.groupIndex) or isProvided(payload.groupUuid) then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "groupIndex/groupUuid require trackIndex, or omit all locators to use the current piano-roll Group"
        )
    end
    local currentReference = safeCall(function()
        return SV:getMainEditor():getCurrentGroup()
    end, nil)
    local current = locateReference(currentReference)
    if not current or current.instrumental then
        raiseBridgeError(
            "GROUP_NOT_FOUND",
            "The piano roll does not have a current vocal Group"
        )
    end
    return resolveGroup({
        trackIndex = current.trackIndex,
        groupIndex = current.groupIndex,
        groupUuid = current.groupUuid
    })
end

function handlers.get_group_voice(payload)
    payload = requireObject(payload, "payload")
    local _project, _track, trackIndex, reference, group, groupIndex =
        resolveCurrentOrExplicitVoiceGroup(payload)
    local result = serializeGroupVoice(reference, trackIndex, groupIndex)
    result.selectionContext = getTargetSelectionContext(reference, group)
    return result
end

local function requestedRangeMatch(payload)
    local rangeMatch =
        optionalString(payload.rangeMatch, "rangeMatch", false) or "overlap"
    if rangeMatch ~= "overlap" and rangeMatch ~= "onset" then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "rangeMatch must be overlap or onset"
        )
    end
    return rangeMatch
end

local function findFirstNoteOnsetAtLeast(
    group,
    timeOffset,
    targetPosition
)
    local left = 1
    local right = group:getNumNotes() + 1
    local inspectedCount = 0
    while left < right do
        local middle = math.floor((left + right) / 2)
        local note = group:getNote(middle)
        inspectedCount = inspectedCount + 1
        if note:getOnset() + timeOffset < targetPosition then
            left = middle + 1
        else
            right = middle
        end
    end
    return left, inspectedCount
end

function handlers.get_note_phoneme_data(payload)
    payload = requireObject(payload, "payload")
    local mode = responseMode(payload)
    local project, _track, trackIndex, reference, group, groupIndex = resolveGroup(payload)
    local offset = optionalInteger(payload.offset, "offset", 0, nil, 0)
    local limit = optionalInteger(payload.limit, "limit", 1, 1000, 64)
    local includeComputedPhonemes = optionalBoolean(
        payload.includeComputedPhonemes,
        "includeComputedPhonemes"
    )
    if includeComputedPhonemes == nil then
        includeComputedPhonemes = true
    end
    local includeRawAttributes = optionalBoolean(
        payload.includeRawAttributes,
        "includeRawAttributes"
    )
    if includeRawAttributes == nil then
        includeRawAttributes = mode == "full"
    end
    local includeComputedAttributes = optionalBoolean(
        payload.includeComputedAttributes,
        "includeComputedAttributes"
    )
    if includeComputedAttributes == nil then
        includeComputedAttributes = mode == "full"
    end
    local includePitch = optionalBoolean(payload.includePitch, "includePitch")
    if includePitch == nil then
        includePitch = false
    end

    local hasStartSeconds = isProvided(payload.startSeconds)
    local hasEndSeconds = isProvided(payload.endSeconds)
    if hasStartSeconds ~= hasEndSeconds then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "startSeconds and endSeconds must be supplied together"
        )
    end
    local startSeconds = nil
    local endSeconds = nil
    local startBlick = nil
    local endBlick = nil
    local timeAxis = nil
    local rangeMatch = requestedRangeMatch(payload)
    if hasStartSeconds then
        startSeconds = requireFiniteNumber(payload.startSeconds, "startSeconds", 0)
        endSeconds = requireFiniteNumber(payload.endSeconds, "endSeconds", startSeconds)
        timeAxis = project:getTimeAxis()
        startBlick = timeAxis:getBlickFromSeconds(startSeconds)
        endBlick = timeAxis:getBlickFromSeconds(endSeconds)
    end

    local noteCount = group:getNumNotes()
    local requestedNoteIndices = nil
    if isProvided(payload.noteIndices) then
        local values = requireArray(payload.noteIndices, "noteIndices", 0, 512)
        local seenNoteIndices = {}
        requestedNoteIndices = json.array()
        for index = 1, #values do
            local noteIndex = requireInteger(
                values[index],
                "noteIndices[" .. index .. "]",
                1,
                noteCount
            )
            if not seenNoteIndices[noteIndex] then
                seenNoteIndices[noteIndex] = true
                requestedNoteIndices[#requestedNoteIndices + 1] = noteIndex
            end
        end
        table.sort(requestedNoteIndices)
    end

    local computedPhonemes = json.array()
    if includeComputedPhonemes then
        computedPhonemes = SV:getPhonemesForGroup(reference)
    end
    local computedAttributes = json.array()
    if includeComputedAttributes then
        computedAttributes = SV:getComputedAttributesForGroup(reference)
    end
    local selectionContext, selectedNoteIndices =
        getTargetSelectionContext(reference, group)
    local notes = json.array()
    local matchedNoteCount = 0
    local scannedNoteCount = 0
    local timeOffset = reference:getTimeOffset()
    local groupUuid = group:getUUID()
    local scanMode = "page_projection"
    if requestedNoteIndices ~= nil then
        scanMode = hasStartSeconds and "index_time_range" or "index_projection"
    elseif hasStartSeconds then
        scanMode = rangeMatch == "onset"
            and "onset_binary"
            or "time_range"
    end

    local function serializeMatchedNote(
        noteIndex,
        note,
        absoluteOnset,
        absoluteEnd
    )
        local attributeValue = note:getAttributes()
        local sanitizedAttributeValue = sanitizeForJson(attributeValue)
        local rawAttributes = type(attributeValue) == "table"
            and attributeValue
            or {}
        local sanitizedAttributes = type(attributeValue) == "table"
            and sanitizedAttributeValue
            or {}
        local encodedAttributes = json.encode(sanitizedAttributeValue)
        local phonemeAttributes = json.array()
        if type(sanitizedAttributes.phonemes) == "table" then
            for index = 1, #sanitizedAttributes.phonemes do
                phonemeAttributes[index] = sanitizedAttributes.phonemes[index]
            end
        end

        local serialized = {
            noteIndex = noteIndex,
            selected = selectedNoteIndices[noteIndex] == true,
            fingerprint = makeNoteFingerprint(
                groupUuid,
                noteIndex,
                note,
                encodedAttributes
            ),
            lyrics = note:getLyrics(),
            phonemeSequence = note:getPhonemes(),
            languageOverride = safeCall(function()
                return note:getLanguageOverride()
            end, ""),
            phonesetOverride = valueOrNull(HOST_2_3.phonesetValue(rawAttributes)),
            evenSyllableDuration = valueOrNull(
                rawAttributes.evenSyllableDuration
            ),
            phonemeAttributes = phonemeAttributes
        }
        if includeComputedPhonemes then
            serialized.computedPhonemes =
                valueOrNull(computedPhonemes[noteIndex])
        end
        if includeRawAttributes then
            serialized.attributes = sanitizedAttributes
        end
        if includeComputedAttributes then
            serialized.computedAttributes =
                valueOrNull(sanitizeForJson(computedAttributes[noteIndex]))
        end
        if mode == "compact" then
            if timeAxis == nil then
                timeAxis = project:getTimeAxis()
            end
            local absoluteOnsetSeconds =
                timeAxis:getSecondsFromBlick(absoluteOnset)
            local absoluteEndSeconds =
                timeAxis:getSecondsFromBlick(absoluteEnd)
            serialized.onset = note:getOnset()
            serialized.duration = note:getDuration()
            serialized.absoluteOnset = absoluteOnset
            serialized.absoluteOnsetSeconds = absoluteOnsetSeconds
            serialized.absoluteEndSeconds = absoluteEndSeconds
            serialized.absoluteDurationSeconds =
                absoluteEndSeconds - absoluteOnsetSeconds
        end
        if includePitch then
            serialized.pitch = note:getPitch()
            serialized.absolutePitch =
                note:getPitch() + reference:getPitchOffset()
            serialized.detune = note:getDetune()
        end
        notes[#notes + 1] = serialized
    end

    if not hasStartSeconds then
        local sourceCount = requestedNoteIndices ~= nil
            and #requestedNoteIndices
            or noteCount
        matchedNoteCount = sourceCount
        local firstResult = math.min(offset + 1, sourceCount + 1)
        local lastResult = math.min(offset + limit, sourceCount)
        for sourceIndex = firstResult, lastResult do
            local noteIndex = requestedNoteIndices ~= nil
                and requestedNoteIndices[sourceIndex]
                or sourceIndex
            local note = group:getNote(noteIndex)
            scannedNoteCount = scannedNoteCount + 1
            serializeMatchedNote(
                noteIndex,
                note,
                note:getOnset() + timeOffset,
                note:getEnd() + timeOffset
            )
        end
    else
        local sourceCount = requestedNoteIndices ~= nil
            and #requestedNoteIndices
            or noteCount
        local firstSourceIndex = 1
        if rangeMatch == "onset" and requestedNoteIndices == nil then
            firstSourceIndex, scannedNoteCount =
                findFirstNoteOnsetAtLeast(group, timeOffset, startBlick)
        elseif rangeMatch == "onset" then
            scanMode = "index_onset_range"
        end
        for sourceIndex = firstSourceIndex, sourceCount do
            local noteIndex = requestedNoteIndices ~= nil
                and requestedNoteIndices[sourceIndex]
                or sourceIndex
            local note = group:getNote(noteIndex)
            scannedNoteCount = scannedNoteCount + 1
            local absoluteOnset = note:getOnset() + timeOffset
            if absoluteOnset > endBlick then
                break
            end
            local absoluteEnd = note:getEnd() + timeOffset
            local matchesRange = rangeMatch == "onset"
                and absoluteOnset >= startBlick
                or absoluteEnd >= startBlick
            if matchesRange then
                matchedNoteCount = matchedNoteCount + 1
                if matchedNoteCount > offset and #notes < limit then
                    serializeMatchedNote(
                        noteIndex,
                        note,
                        absoluteOnset,
                        absoluteEnd
                    )
                end
            end
        end
    end

    return {
        trackIndex = trackIndex,
        groupIndex = groupIndex,
        groupUuid = groupUuid,
        selectionContext = selectionContext,
        noteCount = noteCount,
        matchedNoteCount = matchedNoteCount,
        returnedNoteOffset = offset,
        returnedNoteCount = #notes,
        hasMore = matchedNoteCount > offset + #notes,
        computedPhonemesIncluded = includeComputedPhonemes,
        phonemesPending = includeComputedPhonemes
            and noteCount > 0
            and #computedPhonemes == 0,
        attributesPending = includeComputedAttributes
            and noteCount > 0
            and #computedAttributes == 0,
        scanMode = scanMode,
        scannedNoteCount = scannedNoteCount,
        rangeMatch = hasStartSeconds and rangeMatch or JSON_NULL,
        coverage = hasStartSeconds
            and (rangeMatch == "onset" and "onset_only" or "complete_overlap")
            or "explicit_notes",
        mayExcludeEarlierSustains =
            hasStartSeconds and rangeMatch == "onset" or false,
        responseMode = mode,
        notes = notes
    }
end

local function roundedMetric(value)
    if type(value) ~= "number" then
        return JSON_NULL
    end
    if value >= 0 then
        return math.floor(value * 10000 + 0.5) / 10000
    end
    return math.ceil(value * 10000 - 0.5) / 10000
end

local function compactPhraseNoteDefaults(notes)
    for index = 1, #notes do
        local note = notes[index]
        note.absoluteOnsetSeconds =
            roundedMetric(note.absoluteOnsetSeconds)
        note.absoluteEndSeconds =
            roundedMetric(note.absoluteEndSeconds)
        note.absoluteDurationSeconds =
            roundedMetric(note.absoluteDurationSeconds)
        if note.selected == false then
            note.selected = nil
        end
        if note.detune == 0 then
            note.detune = nil
        end
        if note.phonemeSequence == "" then
            note.phonemeSequence = nil
        end
        if note.languageOverride == "" then
            note.languageOverride = nil
        end
        if note.phonesetOverride == JSON_NULL
            or note.phonesetOverride == "" then
            note.phonesetOverride = nil
        end
        if note.evenSyllableDuration == JSON_NULL
            or note.evenSyllableDuration == true then
            note.evenSyllableDuration = nil
        end
        if type(note.phonemeAttributes) == "table"
            and #note.phonemeAttributes == 0 then
            note.phonemeAttributes = nil
        end
    end
end

local function analyzePhraseNotes(notes, breathGapSeconds, recommendationLimit)
    local analysis = {
        noteCount = #notes,
        startPosition = JSON_NULL,
        endPosition = JSON_NULL,
        startSeconds = JSON_NULL,
        endSeconds = JSON_NULL,
        durationSeconds = 0,
        voicedDurationSeconds = 0,
        meanNoteDurationSeconds = JSON_NULL,
        minimumPitch = JSON_NULL,
        maximumPitch = JSON_NULL,
        pitchRangeSemitones = JSON_NULL,
        meanPitch = JSON_NULL,
        gapCount = 0,
        breathGapCount = 0,
        overlapCount = 0,
        largeLeapCount = 0,
        sustainedNoteCount = 0,
        shortNoteCount = 0
    }
    local recommendations = json.array()
    if #notes == 0 then
        return analysis, recommendations
    end

    local gaps = json.array()
    local overlaps = json.array()
    local leaps = json.array()
    local sustains = json.array()
    local shortNotes = json.array()
    local minimumPitch = nil
    local maximumPitch = nil
    local pitchTotal = 0
    local phraseStart = nil
    local phraseEnd = nil
    local phraseStartSeconds = nil
    local phraseEndSeconds = nil
    local voicedDurationSeconds = 0
    local previous = nil

    for index = 1, #notes do
        local note = notes[index]
        local pitch = note.absolutePitch
        local onset = note.absoluteOnset
        local ending = onset + note.duration
        local onsetSeconds = note.absoluteOnsetSeconds
        local endSeconds = note.absoluteEndSeconds
        local durationSeconds = note.absoluteDurationSeconds
        phraseStart = phraseStart == nil and onset or math.min(phraseStart, onset)
        phraseEnd = phraseEnd == nil and ending or math.max(phraseEnd, ending)
        phraseStartSeconds = phraseStartSeconds == nil
            and onsetSeconds
            or math.min(phraseStartSeconds, onsetSeconds)
        phraseEndSeconds = phraseEndSeconds == nil
            and endSeconds
            or math.max(phraseEndSeconds, endSeconds)
        voicedDurationSeconds = voicedDurationSeconds + durationSeconds
        minimumPitch = minimumPitch == nil and pitch or math.min(minimumPitch, pitch)
        maximumPitch = maximumPitch == nil and pitch or math.max(maximumPitch, pitch)
        pitchTotal = pitchTotal + pitch

        if durationSeconds >= 0.75 then
            analysis.sustainedNoteCount = analysis.sustainedNoteCount + 1
            sustains[#sustains + 1] = {
                noteIndex = note.noteIndex,
                durationSeconds = roundedMetric(durationSeconds)
            }
        elseif durationSeconds <= 0.18 then
            analysis.shortNoteCount = analysis.shortNoteCount + 1
            shortNotes[#shortNotes + 1] = {
                noteIndex = note.noteIndex,
                durationSeconds = roundedMetric(durationSeconds)
            }
        end

        if previous ~= nil then
            local gapSeconds = onsetSeconds - previous.absoluteEndSeconds
            local interval = math.abs(pitch - previous.absolutePitch)
            if gapSeconds > 0 then
                analysis.gapCount = analysis.gapCount + 1
                if gapSeconds >= breathGapSeconds then
                    analysis.breathGapCount = analysis.breathGapCount + 1
                    gaps[#gaps + 1] = {
                        afterNoteIndex = previous.noteIndex,
                        beforeNoteIndex = note.noteIndex,
                        gapSeconds = roundedMetric(gapSeconds)
                    }
                end
            elseif gapSeconds < -0.02 then
                analysis.overlapCount = analysis.overlapCount + 1
                overlaps[#overlaps + 1] = {
                    noteIndices = json.array({
                        previous.noteIndex,
                        note.noteIndex
                    }),
                    overlapSeconds = roundedMetric(-gapSeconds)
                }
            end
            if interval >= 5 then
                analysis.largeLeapCount = analysis.largeLeapCount + 1
                leaps[#leaps + 1] = {
                    noteIndices = json.array({
                        previous.noteIndex,
                        note.noteIndex
                    }),
                    intervalSemitones = roundedMetric(interval)
                }
            end
        end
        previous = note
    end

    analysis.startPosition = phraseStart
    analysis.endPosition = phraseEnd
    analysis.startSeconds = roundedMetric(phraseStartSeconds)
    analysis.endSeconds = roundedMetric(phraseEndSeconds)
    analysis.durationSeconds = roundedMetric(
        phraseEndSeconds - phraseStartSeconds
    )
    analysis.voicedDurationSeconds = roundedMetric(voicedDurationSeconds)
    analysis.meanNoteDurationSeconds = roundedMetric(
        voicedDurationSeconds / #notes
    )
    analysis.minimumPitch = minimumPitch
    analysis.maximumPitch = maximumPitch
    analysis.pitchRangeSemitones = roundedMetric(maximumPitch - minimumPitch)
    analysis.meanPitch = roundedMetric(pitchTotal / #notes)

    local function appendRecommendations(candidates, kind, priority)
        for index = 1, #candidates do
            if #recommendations >= recommendationLimit then
                return
            end
            local recommendation = {
                kind = kind,
                priority = priority
            }
            for key, value in pairs(candidates[index]) do
                recommendation[key] = value
            end
            recommendations[#recommendations + 1] = recommendation
        end
    end

    appendRecommendations(overlaps, "timing_overlap", "high")
    appendRecommendations(leaps, "pitch_transition", "medium")
    appendRecommendations(sustains, "sustain_expression", "medium")
    appendRecommendations(gaps, "breath_opportunity", "low")
    appendRecommendations(shortNotes, "dense_articulation", "low")
    return analysis, recommendations
end

local function serializePhraseVoice(reference, trackIndex, groupIndex)
    local rawVoice = safeCall(function()
        return reference:getVoice()
    end, {})
    if type(rawVoice) ~= "table" then
        rawVoice = {}
    end
    local parameters = {}
    for publicName, definition in pairs(GROUP_VOICE_PARAMETERS) do
        parameters[publicName] = valueOrNull(rawVoice[definition.hostKey])
    end
    return {
        trackIndex = trackIndex,
        groupIndex = groupIndex,
        referenceFingerprint = makeReferenceFingerprint(reference),
        parameters = parameters,
        vocalModes = type(rawVoice.vocalModeParams) == "table"
            and sanitizeForJson(rawVoice.vocalModeParams)
            or {}
    }
end

local function summarizePhraseAutomationRange(
    automation,
    serialized,
    beginPosition,
    endPosition
)
    local rawPoints = automation:getPoints(beginPosition, endPosition)
    local middlePosition = math.floor((beginPosition + endPosition) / 2)
    local startValue = automation:get(beginPosition)
    local middleValue = automation:get(middlePosition)
    local endValue = automation:get(endPosition)
    local minimumValue = math.min(startValue, middleValue, endValue)
    local maximumValue = math.max(startValue, middleValue, endValue)
    for index = 1, #rawPoints do
        minimumValue = math.min(minimumValue, rawPoints[index][2])
        maximumValue = math.max(maximumValue, rawPoints[index][2])
    end
    return {
        parameter = serialized.parameter,
        interpolation = serialized.interpolation,
        fingerprint = serialized.fingerprint,
        totalPointCount = serialized.pointCount,
        pointCountInRange = #rawPoints,
        samples = {
            start = roundedMetric(startValue),
            middle = roundedMetric(middleValue),
            ending = roundedMetric(endValue)
        },
        minimum = roundedMetric(minimumValue),
        maximum = roundedMetric(maximumValue),
        range = roundedMetric(maximumValue - minimumValue)
    }
end

local function summarizePhraseAutomation(
    group,
    parameterName,
    beginPosition,
    endPosition
)
    local automation, serialized = serializeAutomation(group, parameterName)
    return summarizePhraseAutomationRange(
        automation,
        serialized,
        beginPosition,
        endPosition
    )
end

local function summarizeComputedPitch(
    reference,
    startPosition,
    endPosition,
    frames
)
    if frames <= 0 or startPosition == JSON_NULL or endPosition == JSON_NULL then
        return {
            included = false
        }
    end
    local interval = frames == 1
        and math.max(1, endPosition - startPosition)
        or math.max(1, math.floor((endPosition - startPosition) / (frames - 1)))
    local rawPitch = SV:getComputedPitchForGroup(
        reference,
        startPosition,
        interval,
        frames
    )
    local minimumPitch = nil
    local maximumPitch = nil
    local pitchTotal = 0
    local voicedFrames = 0
    for index = 1, frames do
        local value = rawPitch[index]
        if type(value) == "number" then
            minimumPitch = minimumPitch == nil
                and value
                or math.min(minimumPitch, value)
            maximumPitch = maximumPitch == nil
                and value
                or math.max(maximumPitch, value)
            pitchTotal = pitchTotal + value
            voicedFrames = voicedFrames + 1
        end
    end
    return {
        included = true,
        requestedFrames = frames,
        returnedFrames = #rawPitch,
        voicedFrames = voicedFrames,
        pending = #rawPitch == 0,
        interval = interval,
        minimumPitch = roundedMetric(minimumPitch),
        maximumPitch = roundedMetric(maximumPitch),
        pitchRangeSemitones = minimumPitch ~= nil
            and roundedMetric(maximumPitch - minimumPitch)
            or JSON_NULL,
        meanPitch = voicedFrames > 0
            and roundedMetric(pitchTotal / voicedFrames)
            or JSON_NULL
    }
end

local function applyPhrasePageCursor(payload, group)
    if not isProvided(payload.pageCursor) then
        return false
    end
    if isProvided(payload.noteIndices)
        or isProvided(payload.startSeconds)
        or isProvided(payload.endSeconds)
        or isProvided(payload.ranges) then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "pageCursor cannot be combined with notes or time ranges"
        )
    end
    local suppliedOffset = optionalInteger(
        payload.offset,
        "offset",
        0,
        nil,
        0
    )
    if suppliedOffset ~= 0 then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "pageCursor cannot be combined with a non-zero offset"
        )
    end
    local cursor = requireObject(payload.pageCursor, "pageCursor")
    local noteCount = group:getNumNotes()
    local anchorNoteIndex = requireInteger(
        cursor.anchorNoteIndex,
        "pageCursor.anchorNoteIndex",
        1,
        noteCount
    )
    local nextNoteIndex = requireInteger(
        cursor.nextNoteIndex,
        "pageCursor.nextNoteIndex",
        1,
        noteCount
    )
    if nextNoteIndex ~= anchorNoteIndex + 1 then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "pageCursor.nextNoteIndex must immediately follow its anchor"
        )
    end
    local expectedFingerprint = requireString(
        cursor.fingerprint,
        "pageCursor.fingerprint",
        false
    )
    local anchorNote = group:getNote(anchorNoteIndex)
    local actualFingerprint = makeNoteFingerprint(
        group:getUUID(),
        anchorNoteIndex,
        anchorNote
    )
    if actualFingerprint ~= expectedFingerprint then
        raiseBridgeError(
            "STALE_RANGE_CURSOR",
            "The range cursor boundary changed; read the page again.",
            {
                anchorNoteIndex = anchorNoteIndex,
                nextNoteIndex = nextNoteIndex
            }
        )
    end
    payload.offset = nextNoteIndex - 1
    payload.preferSelectedNotes = false
    return true
end

local function collectPhraseRanges(
    payload,
    project,
    reference,
    group
)
    if not isProvided(payload.ranges) then
        return nil
    end
    if isProvided(payload.noteIndices)
        or isProvided(payload.startSeconds)
        or isProvided(payload.endSeconds)
        or isProvided(payload.pageCursor) then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "ranges cannot be combined with noteIndices, a top-level time range, or pageCursor"
        )
    end
    local suppliedOffset = optionalInteger(
        payload.offset,
        "offset",
        0,
        nil,
        0
    )
    if suppliedOffset ~= 0 then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "ranges cannot be combined with a non-zero offset"
        )
    end

    local values = requireArray(payload.ranges, "ranges", 1, 32)
    local timeAxis = project:getTimeAxis()
    local timeOffset = reference:getTimeOffset()
    local rangeMatch = requestedRangeMatch(payload)
    local ranges = json.array()
    local minimumStart = nil
    local maximumEnd = nil
    local minimumStartSeconds = nil
    local maximumEndSeconds = nil
    for index = 1, #values do
        local value = requireObject(values[index], "ranges[" .. index .. "]")
        local startSeconds = requireFiniteNumber(
            value.startSeconds,
            "ranges[" .. index .. "].startSeconds",
            0
        )
        local endSeconds = requireFiniteNumber(
            value.endSeconds,
            "ranges[" .. index .. "].endSeconds",
            startSeconds
        )
        local startPosition = timeAxis:getBlickFromSeconds(startSeconds)
        local endPosition = timeAxis:getBlickFromSeconds(endSeconds)
        local range = {
            rangeIndex = index,
            startSeconds = startSeconds,
            endSeconds = endSeconds,
            startPosition = startPosition,
            endPosition = endPosition,
            beginGroupPosition = math.max(0, startPosition - timeOffset),
            endGroupPosition = math.max(0, endPosition - timeOffset),
            noteIndices = json.array()
        }
        if isProvided(value.label) then
            range.label = requireString(
                value.label,
                "ranges[" .. index .. "].label",
                false
            )
        end
        ranges[#ranges + 1] = range
        minimumStart = minimumStart == nil
            and startPosition
            or math.min(minimumStart, startPosition)
        maximumEnd = maximumEnd == nil
            and endPosition
            or math.max(maximumEnd, endPosition)
        minimumStartSeconds = minimumStartSeconds == nil
            and startSeconds
            or math.min(minimumStartSeconds, startSeconds)
        maximumEndSeconds = maximumEndSeconds == nil
            and endSeconds
            or math.max(maximumEndSeconds, endSeconds)
    end

    local firstNoteIndex = 1
    local scannedNoteCount = 0
    if rangeMatch == "onset" then
        firstNoteIndex, scannedNoteCount = findFirstNoteOnsetAtLeast(
            group,
            timeOffset,
            minimumStart
        )
    end
    local matched = {}
    local noteIndices = json.array()
    for noteIndex = firstNoteIndex, group:getNumNotes() do
        local note = group:getNote(noteIndex)
        scannedNoteCount = scannedNoteCount + 1
        local absoluteOnset = note:getOnset() + timeOffset
        if absoluteOnset > maximumEnd then
            break
        end
        local absoluteEnd = note:getEnd() + timeOffset
        for rangeIndex = 1, #ranges do
            local range = ranges[rangeIndex]
            local matches = rangeMatch == "onset"
                and absoluteOnset >= range.startPosition
                or absoluteEnd >= range.startPosition
            if matches and absoluteOnset <= range.endPosition then
                range.noteIndices[#range.noteIndices + 1] = noteIndex
                if not matched[noteIndex] then
                    matched[noteIndex] = true
                    noteIndices[#noteIndices + 1] = noteIndex
                    if #noteIndices > 256 then
                        raiseBridgeError(
                            "RANGE_RESULT_LIMIT_EXCEEDED",
                            "The combined ranges match more than 256 notes; split the request into smaller batches."
                        )
                    end
                end
            end
        end
    end
    return {
        ranges = ranges,
        noteIndices = noteIndices,
        rangeMatch = rangeMatch,
        scannedNoteCount = scannedNoteCount,
        minimumStart = minimumStart,
        maximumEnd = maximumEnd,
        minimumStartSeconds = minimumStartSeconds,
        maximumEndSeconds = maximumEndSeconds
    }
end

local PHRASE_INCLUDE_KEYS = {
    notes = true,
    voice = true,
    automation = true,
    analysis = true,
    recommendations = true,
    pitchAnalysis = true,
    selection = true,
    diagnostics = true
}

local function phraseIncludes(payload)
    if not isProvided(payload.include) then
        return {
            notes = true,
            voice = true,
            automation = true,
            analysis = true,
            recommendations = true,
            pitchAnalysis = true,
            selection = true,
            diagnostics = true
        }
    end
    local requested = requireArray(payload.include, "include", 0, 8)
    local result = {}
    for index = 1, #requested do
        local name = requireString(
            requested[index],
            "include[" .. index .. "]",
            false
        )
        if not PHRASE_INCLUDE_KEYS[name] then
            raiseBridgeError(
                "INVALID_ARGUMENT",
                "Unsupported get_phrase_context include field",
                { include = name }
            )
        end
        if result[name] then
            raiseBridgeError(
                "INVALID_ARGUMENT",
                "get_phrase_context include contains a duplicate",
                { include = name }
            )
        end
        result[name] = true
    end
    return result
end

local function phraseBounds(notes)
    local result = {
        startPosition = JSON_NULL,
        endPosition = JSON_NULL,
        startSeconds = JSON_NULL,
        endSeconds = JSON_NULL
    }
    for index = 1, #notes do
        local note = notes[index]
        local onset = note.absoluteOnset
        local ending = note.absoluteEnd or (onset + note.duration)
        local onsetSeconds = note.absoluteOnsetSeconds
        local endSeconds = note.absoluteEndSeconds
        result.startPosition = result.startPosition == JSON_NULL
            and onset
            or math.min(result.startPosition, onset)
        result.endPosition = result.endPosition == JSON_NULL
            and ending
            or math.max(result.endPosition, ending)
        result.startSeconds = result.startSeconds == JSON_NULL
            and onsetSeconds
            or math.min(result.startSeconds, onsetSeconds)
        result.endSeconds = result.endSeconds == JSON_NULL
            and endSeconds
            or math.max(result.endSeconds, endSeconds)
    end
    return result
end

function handlers.get_phrase_context(payload)
    payload = requireObject(payload, "payload")
    local phrasePayload = {}
    for key, value in pairs(payload) do
        phrasePayload[key] = value
    end
    local includes = phraseIncludes(phrasePayload)

    local locatorSource = "explicit"
    if not isProvided(phrasePayload.trackIndex) then
        if isProvided(phrasePayload.groupIndex)
            or isProvided(phrasePayload.groupUuid) then
            raiseBridgeError(
                "INVALID_ARGUMENT",
                "groupIndex/groupUuid require trackIndex, or omit all locators to use the current piano-roll Group"
            )
        end
        local currentReference = safeCall(function()
            return SV:getMainEditor():getCurrentGroup()
        end, nil)
        local current = locateReference(currentReference)
        if not current or current.instrumental then
            raiseBridgeError(
                "GROUP_NOT_FOUND",
                "The piano roll does not have a current vocal Group"
            )
        end
        phrasePayload.trackIndex = current.trackIndex
        phrasePayload.groupIndex = current.groupIndex
        phrasePayload.groupUuid = current.groupUuid
        locatorSource = "current_editor"
    end

    local project, _track, trackIndex, reference, group, groupIndex =
        resolveGroup(phrasePayload)
    local cursorPage = applyPhrasePageCursor(phrasePayload, group)
    local multiRange = collectPhraseRanges(
        phrasePayload,
        project,
        reference,
        group
    )
    local selectionContext, selectedNoteIndices =
        getTargetSelectionContext(reference, group)
    local hasExplicitIndices = isProvided(phrasePayload.noteIndices)
    local hasTimeRange = isProvided(phrasePayload.startSeconds)
        or isProvided(phrasePayload.endSeconds)
    local hasMultipleRanges = multiRange ~= nil
    local preferSelectedNotes = optionalBoolean(
        phrasePayload.preferSelectedNotes,
        "preferSelectedNotes"
    )
    if preferSelectedNotes == nil then
        preferSelectedNotes = true
    end
    local scopeSource = hasMultipleRanges and "multi_range"
        or (cursorPage and "cursor_page")
        or (hasExplicitIndices and "note_indices")
        or (hasTimeRange and "seconds_range" or "page")
    if not hasExplicitIndices
        and not hasTimeRange
        and not hasMultipleRanges
        and not cursorPage
        and preferSelectedNotes
        and selectionContext.selectedNoteCount > 0 then
        local selected = json.array()
        for noteIndex, selectedValue in pairs(selectedNoteIndices) do
            if selectedValue then
                selected[#selected + 1] = noteIndex
            end
        end
        table.sort(selected)
        phrasePayload.noteIndices = selected
        scopeSource = "selected_notes"
    end

    phrasePayload.responseMode = "compact"
    phrasePayload.includeRawAttributes = false
    phrasePayload.includeComputedAttributes = false
    phrasePayload.includePitch = true
    phrasePayload.offset = optionalInteger(
        phrasePayload.offset,
        "offset",
        0,
        nil,
        0
    )
    phrasePayload.limit = optionalInteger(
        phrasePayload.limit,
        "limit",
        1,
        256,
        64
    )
    if hasMultipleRanges then
        phrasePayload.noteIndices = multiRange.noteIndices
        phrasePayload.ranges = nil
        phrasePayload.offset = 0
        phrasePayload.limit = 256
    end
    local noteData = handlers.get_note_phoneme_data(phrasePayload)
    if hasMultipleRanges then
        noteData.scanMode = multiRange.rangeMatch == "onset"
            and "multi_range_onset_sweep"
            or "multi_range_overlap_sweep"
        noteData.rangeScannedNoteCount = multiRange.scannedNoteCount
        noteData.serializationScannedNoteCount = noteData.scannedNoteCount
        noteData.scannedNoteCount =
            multiRange.scannedNoteCount + noteData.scannedNoteCount
        noteData.rangeMatch = multiRange.rangeMatch
        noteData.coverage = multiRange.rangeMatch == "onset"
            and "onset_only"
            or "complete_overlap"
        noteData.mayExcludeEarlierSustains =
            multiRange.rangeMatch == "onset"
        noteData.multiRange = true
    end
    compactPhraseNoteDefaults(noteData.notes)
    noteData.noteDefaultsOmitted = true
    noteData.secondsPrecision = 0.0001
    local breathGapSeconds = optionalNumber(
        phrasePayload.breathGapSeconds,
        "breathGapSeconds",
        0.05,
        2
    ) or 0.18
    local recommendationLimit = optionalInteger(
        phrasePayload.recommendationLimit,
        "recommendationLimit",
        0,
        32,
        12
    )
    local analysis = phraseBounds(noteData.notes)
    local recommendations = json.array()
    if includes.analysis or includes.recommendations then
        analysis, recommendations = analyzePhraseNotes(
            noteData.notes,
            breathGapSeconds,
            recommendationLimit
        )
    end
    if hasMultipleRanges then
        local noteByIndex = {}
        for index = 1, #noteData.notes do
            local note = noteData.notes[index]
            noteByIndex[note.noteIndex] = note
        end
        for rangeIndex = 1, #multiRange.ranges do
            local range = multiRange.ranges[rangeIndex]
            local rangeNotes = json.array()
            for noteIndexIndex = 1, #range.noteIndices do
                local note = noteByIndex[range.noteIndices[noteIndexIndex]]
                if note ~= nil then
                    rangeNotes[#rangeNotes + 1] = note
                end
            end
            if includes.analysis or includes.recommendations then
                range.analysis, range.recommendations = analyzePhraseNotes(
                    rangeNotes,
                    breathGapSeconds,
                    recommendationLimit
                )
                if not includes.analysis then
                    range.analysis = nil
                end
                if not includes.recommendations then
                    range.recommendations = nil
                end
            end
        end
        analysis = {
            multiRange = true,
            rangeCount = #multiRange.ranges,
            uniqueNoteCount = #noteData.notes,
            startPosition = multiRange.minimumStart,
            endPosition = multiRange.maximumEnd,
            startSeconds = roundedMetric(multiRange.minimumStartSeconds),
            endSeconds = roundedMetric(multiRange.maximumEndSeconds),
            spanSeconds = roundedMetric(
                multiRange.maximumEndSeconds - multiRange.minimumStartSeconds
            ),
            crossRangeTransitionsExcluded = true
        }
        recommendations = json.array()
    end

    local beginPosition = 0
    local endPosition = 0
    if hasMultipleRanges then
        beginPosition = math.max(
            0,
            multiRange.minimumStart - reference:getTimeOffset()
        )
        endPosition = math.max(
            beginPosition,
            multiRange.maximumEnd - reference:getTimeOffset()
        )
    elseif analysis.startPosition ~= JSON_NULL then
        beginPosition =
            math.max(0, analysis.startPosition - reference:getTimeOffset())
        endPosition =
            math.max(beginPosition, analysis.endPosition - reference:getTimeOffset())
    elseif isProvided(phrasePayload.startSeconds)
        and isProvided(phrasePayload.endSeconds) then
        local timeAxis = getProject():getTimeAxis()
        beginPosition = math.max(
            0,
            timeAxis:getBlickFromSeconds(phrasePayload.startSeconds)
                - reference:getTimeOffset()
        )
        endPosition = math.max(
            beginPosition,
            timeAxis:getBlickFromSeconds(phrasePayload.endSeconds)
                - reference:getTimeOffset()
        )
    end

    local requestedAutomation = includes.automation
        and isProvided(phrasePayload.automationParameters)
        and requireArray(
            phrasePayload.automationParameters,
            "automationParameters",
            0,
            8
        )
        or (includes.automation
            and json.array({ "loudness", "tension", "breathiness" })
            or json.array())
    local automation = json.array()
    local seenParameters = {}
    for index = 1, #requestedAutomation do
        local parameter = requireString(
            requestedAutomation[index],
            "automationParameters[" .. index .. "]",
            false
        )
        if seenParameters[parameter] then
            raiseBridgeError(
                "INVALID_ARGUMENT",
                "automationParameters contains a duplicate",
                { parameter = parameter }
            )
        end
        seenParameters[parameter] = true
        if hasMultipleRanges then
            local curve, serialized = serializeAutomation(group, parameter)
            local rangeSummaries = json.array()
            for rangeIndex = 1, #multiRange.ranges do
                local range = multiRange.ranges[rangeIndex]
                local summary = summarizePhraseAutomationRange(
                    curve,
                    serialized,
                    range.beginGroupPosition,
                    range.endGroupPosition
                )
                summary.rangeIndex = rangeIndex
                summary.parameter = nil
                summary.interpolation = nil
                summary.fingerprint = nil
                summary.totalPointCount = nil
                rangeSummaries[#rangeSummaries + 1] = summary
            end
            automation[#automation + 1] = {
                parameter = serialized.parameter,
                interpolation = serialized.interpolation,
                fingerprint = serialized.fingerprint,
                totalPointCount = serialized.pointCount,
                ranges = rangeSummaries
            }
        else
            automation[#automation + 1] = summarizePhraseAutomation(
                group,
                parameter,
                beginPosition,
                endPosition
            )
        end
    end

    local pitchAnalysisFrames = includes.pitchAnalysis
        and optionalInteger(
            phrasePayload.pitchAnalysisFrames,
            "pitchAnalysisFrames",
            0,
            256,
            0
        )
        or 0
    if hasMultipleRanges
        and pitchAnalysisFrames * #multiRange.ranges > 256 then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "pitchAnalysisFrames times the number of ranges must not exceed 256"
        )
    end
    noteData.scope = {
        locatorSource = locatorSource,
        source = scopeSource,
        beginPosition = beginPosition,
        endPosition = endPosition
    }
    if includes.voice then
        noteData.voice = serializePhraseVoice(reference, trackIndex, groupIndex)
    end
    if includes.analysis then
        noteData.analysis = analysis
    end
    if includes.recommendations then
        noteData.recommendations = recommendations
    end
    noteData.automation = automation
    if hasMultipleRanges then
        noteData.ranges = multiRange.ranges
        local pitchRanges = json.array()
        for rangeIndex = 1, #multiRange.ranges do
            local range = multiRange.ranges[rangeIndex]
            local pitchSummary = summarizeComputedPitch(
                reference,
                range.startPosition,
                range.endPosition,
                pitchAnalysisFrames
            )
            pitchSummary.rangeIndex = rangeIndex
            pitchRanges[#pitchRanges + 1] = pitchSummary
            range.beginGroupPosition = nil
            range.endGroupPosition = nil
        end
        if includes.pitchAnalysis then
            noteData.pitchAnalysis = {
                included = pitchAnalysisFrames > 0,
                framesPerRange = pitchAnalysisFrames,
                ranges = pitchRanges
            }
        end
    else
        if includes.pitchAnalysis then
            noteData.pitchAnalysis = summarizeComputedPitch(
                reference,
                analysis.startPosition,
                analysis.endPosition,
                pitchAnalysisFrames
            )
        end
    end
    if scopeSource == "page" or scopeSource == "cursor_page" then
        local firstNote = noteData.notes[1]
        local lastNote = noteData.notes[#noteData.notes]
        noteData.page = {
            firstNoteIndex = firstNote ~= nil
                and firstNote.noteIndex
                or JSON_NULL,
            lastNoteIndex = lastNote ~= nil
                and lastNote.noteIndex
                or JSON_NULL,
            nextNoteIndex = noteData.hasMore and lastNote ~= nil
                and lastNote.noteIndex + 1
                or JSON_NULL
        }
        if noteData.hasMore and lastNote ~= nil then
            noteData.pageCursor = {
                anchorNoteIndex = lastNote.noteIndex,
                nextNoteIndex = lastNote.noteIndex + 1,
                fingerprint = lastNote.fingerprint
            }
        end
    end
    if not includes.selection then
        noteData.selectionContext = nil
    end
    if not includes.diagnostics then
        noteData.attributesPending = nil
        noteData.computedPhonemesIncluded = nil
        noteData.matchedNoteCount = nil
        noteData.noteDefaultsOmitted = nil
        noteData.phonemesPending = nil
        noteData.rangeScannedNoteCount = nil
        noteData.responseMode = nil
        noteData.returnedNoteCount = nil
        noteData.returnedNoteOffset = nil
        noteData.scannedNoteCount = nil
        noteData.secondsPrecision = nil
        noteData.serializationScannedNoteCount = nil
    end
    return noteData
end

function handlers.get_selection(payload)
    payload = requireObject(payload or {}, "payload")
    local mainEditor = SV:getMainEditor()
    local track = mainEditor:getCurrentTrack()
    local reference = mainEditor:getCurrentGroup()
    if not track or not reference then
        raiseBridgeError("SELECTION_UNAVAILABLE", "The piano roll has no current track or group")
    end

    local group = reference:isInstrumental() and nil or reference:getTarget()
    local selection = mainEditor:getSelection()
    local selectedNotes = selection:getSelectedNotes()
    local serializedNotes = json.array()
    if group then
        for index = 1, #selectedNotes do
            local note = selectedNotes[index]
            local noteIndex = note:getIndexInParent()
            serializedNotes[#serializedNotes + 1] = serializeNote(group, reference, note, noteIndex)
        end
    end

    local selectedGroups = json.array()
    local function appendSelectedGroups(groupReferences, source)
        for index = 1, #groupReferences do
            local locator = locateReference(groupReferences[index])
            if locator then
                locator.source = source
                selectedGroups[#selectedGroups + 1] = locator
            end
        end
    end
    appendSelectedGroups(selection:getSelectedGroups(), "pianoRoll")
    local arrangementSelection = safeCall(function()
        return SV:getArrangement():getSelection()
    end, nil)
    if arrangementSelection then
        appendSelectedGroups(arrangementSelection:getSelectedGroups(), "arrangement")
    end

    local serializedPitchControls = json.array()
    if group then
        local selectedPitchControls = safeCall(function()
            return selection:getSelectedPitchControls()
        end, {})
        for index = 1, #selectedPitchControls do
            local control = selectedPitchControls[index]
            serializedPitchControls[#serializedPitchControls + 1] =
                serializePitchControl(group, control, control:getIndexInParent())
        end
    end

    local selectedAutomation = {}
    local automationParameters = isProvided(payload.automationParameters)
        and requireArray(payload.automationParameters, "automationParameters", 0, 64) or json.array()
    if group then
        for index = 1, #automationParameters do
            local parameter = requireString(
                automationParameters[index],
                "automationParameters[" .. index .. "]",
                false
            )
            local positions = safeCall(function()
                return selection:getSelectedPoints(parameter)
            end, {})
            local automation = group:getParameter(parameter)
            local points = json.array()
            for pointIndex = 1, #positions do
                points[#points + 1] = {
                    position = positions[pointIndex],
                    value = automation:get(positions[pointIndex])
                }
            end
            selectedAutomation[parameter] = points
        end
    end

    return {
        current = locateReference(reference),
        selectionRevision = runtimeState.selectionRevision,
        latestSelectionEvent = valueOrNull(runtimeState.latestSelectionEvent),
        pianoRollHasUnfinishedEdits = safeCall(function()
            return selection:hasUnfinishedEdits()
        end, false),
        arrangementHasUnfinishedEdits = arrangementSelection and safeCall(function()
            return arrangementSelection:hasUnfinishedEdits()
        end, false) or false,
        selectedNoteCount = #serializedNotes,
        selectedNotes = serializedNotes,
        selectedPitchControlCount = #serializedPitchControls,
        selectedPitchControls = serializedPitchControls,
        selectedAutomation = selectedAutomation,
        selectedGroupCount = #selectedGroups,
        selectedGroups = selectedGroups
    }
end

function handlers.set_selection(payload)
    payload = requireObject(payload, "payload")
    local scope = optionalString(payload.scope, "scope", false) or "pianoRoll"
    local operation = requireString(payload.operation, "operation", false)
    local kind = requireString(payload.kind, "kind", false)
    if operation ~= "replace" and operation ~= "add" and operation ~= "remove" and operation ~= "clear" then
        raiseBridgeError("INVALID_ARGUMENT", "operation must be replace, add, remove, or clear")
    end
    local selection
    if scope == "pianoRoll" then
        selection = SV:getMainEditor():getSelection()
    elseif scope == "arrangement" then
        selection = SV:getArrangement():getSelection()
        if kind ~= "groups" and kind ~= "all" then
            raiseBridgeError("INVALID_ARGUMENT", "Arrangement selection only supports groups")
        end
    else
        raiseBridgeError("INVALID_ARGUMENT", "scope must be pianoRoll or arrangement")
    end

    local function clearKind()
        if kind == "all" then
            selection:clearAll()
        elseif kind == "groups" then
            selection:clearGroups()
        elseif kind == "notes" then
            selection:clearNotes()
        elseif kind == "pitchControls" then
            selection:clearPitchControls()
        elseif kind == "automationPoints" then
            local parameter = requireString(payload.parameter, "parameter", false)
            local selected = selection:getSelectedPoints(parameter)
            if #selected > 0 then
                selection:unselectPoints(parameter, selected)
            end
        else
            raiseBridgeError(
                "INVALID_ARGUMENT",
                "kind must be all, groups, notes, pitchControls, or automationPoints"
            )
        end
    end

    if operation == "clear" then
        clearKind()
        return handlers.get_selection({
            automationParameters = isProvided(payload.parameter) and json.array({ payload.parameter }) or json.array()
        })
    end
    if kind == "all" then
        raiseBridgeError("INVALID_ARGUMENT", "kind=all is only valid with operation=clear")
    end
    local adding = operation == "replace" or operation == "add"
    local applySelection

    if kind == "groups" then
        local groups = requireArray(payload.groups, "groups", 1, 512)
        local preparedGroups = {}
        for index = 1, #groups do
            local locator = requireObject(groups[index], "groups[" .. index .. "]")
            local _project, _track, _trackIndex, reference = resolveReference(locator)
            if reference:isMain() then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "SynthV does not allow a track's main group to be selected as a group",
                    {
                        trackIndex = _trackIndex,
                        groupIndex = locator.groupIndex or 1
                    }
                )
            end
            preparedGroups[#preparedGroups + 1] = reference
        end
        applySelection = function()
            for index = 1, #preparedGroups do
                if adding then
                    selection:selectGroup(preparedGroups[index])
                else
                    selection:unselectGroup(preparedGroups[index])
                end
            end
        end
    else
        if scope ~= "pianoRoll" then
            raiseBridgeError("INVALID_ARGUMENT", "Only pianoRoll supports this selection kind")
        end
        local _project, _track, trackIndex, _reference, group, groupIndex = resolveGroup(payload)
        local currentLocation = locateReference(SV:getMainEditor():getCurrentGroup())
        if not currentLocation
            or currentLocation.trackIndex ~= trackIndex
            or currentLocation.groupIndex ~= groupIndex
            or currentLocation.groupUuid ~= group:getUUID() then
            raiseBridgeError(
                "SELECTION_GROUP_MISMATCH",
                "Notes, pitch controls, and automation points must belong to the current piano-roll group"
            )
        end
        if kind == "notes" then
            local notes = requireArray(payload.notes, "notes", 1, 512)
            local preparedNotes = {}
            for index = 1, #notes do
                local target = requireObject(notes[index], "notes[" .. index .. "]")
                local noteIndex = requireInteger(
                    target.noteIndex,
                    "notes[" .. index .. "].noteIndex",
                    1,
                    group:getNumNotes()
                )
                local note = group:getNote(noteIndex)
                if isProvided(target.fingerprint) then
                    note = validateFingerprint(
                        group,
                        noteIndex,
                        requireString(target.fingerprint, "notes[" .. index .. "].fingerprint", false)
                    )
                end
                preparedNotes[#preparedNotes + 1] = note
            end
            applySelection = function()
                for index = 1, #preparedNotes do
                    if adding then
                        selection:selectNote(preparedNotes[index])
                    else
                        selection:unselectNote(preparedNotes[index])
                    end
                end
            end
        elseif kind == "pitchControls" then
            local targets = requireArray(payload.pitchControls, "pitchControls", 1, 512)
            local controls = {}
            for index = 1, #targets do
                local target = requireObject(targets[index], "pitchControls[" .. index .. "]")
                local controlIndex = requireInteger(
                    target.pitchControlIndex,
                    "pitchControls[" .. index .. "].pitchControlIndex",
                    1,
                    group:getNumPitchControls()
                )
                local control = group:getPitchControl(controlIndex)
                if isProvided(target.fingerprint) then
                    validateExpectedFingerprint(
                        serializePitchControl(group, control, controlIndex).fingerprint,
                        requireString(
                            target.fingerprint,
                            "pitchControls[" .. index .. "].fingerprint",
                            false
                        ),
                        "STALE_PITCH_CONTROL",
                        "The pitch control changed after it was read"
                    )
                end
                controls[#controls + 1] = control
            end
            applySelection = function()
                if adding then
                    selection:selectPitchControls(controls)
                else
                    selection:unselectPitchControls(controls)
                end
            end
        elseif kind == "automationPoints" then
            local parameter = requireString(payload.parameter, "parameter", false)
            group:getParameter(parameter)
            local rawPositions = requireArray(payload.positions, "positions", 1, 10000)
            local positions = {}
            for index = 1, #rawPositions do
                positions[#positions + 1] =
                    requireInteger(rawPositions[index], "positions[" .. index .. "]", 0)
            end
            applySelection = function()
                if adding then
                    selection:selectPoints(parameter, positions)
                else
                    selection:unselectPoints(parameter, positions)
                end
            end
        else
            raiseBridgeError(
                "INVALID_ARGUMENT",
                "kind must be groups, notes, pitchControls, or automationPoints"
            )
        end
    end

    if operation == "replace" then
        clearKind()
    end
    applySelection()

    return handlers.get_selection({
        automationParameters = isProvided(payload.parameter) and json.array({ payload.parameter }) or json.array()
    })
end

function handlers.get_computed_group_data(payload)
    payload = requireObject(payload, "payload")
    local _project, _track, trackIndex, reference, group, groupIndex = resolveGroup(payload)
    local offset = optionalInteger(payload.offset, "offset", 0, nil, 0)
    local limit = optionalInteger(payload.limit, "limit", 1, 1000, 64)
    local noteCount = group:getNumNotes()
    local firstIndex = math.min(noteCount + 1, offset + 1)
    local lastIndex = math.min(noteCount, offset + limit)
    local requestedNoteCount = math.max(0, lastIndex - firstIndex + 1)
    local includeAttributes = optionalBoolean(payload.includeAttributes, "includeAttributes")
    if includeAttributes == nil then
        includeAttributes = true
    end

    local result = {
        trackIndex = trackIndex,
        groupIndex = groupIndex,
        groupUuid = group:getUUID(),
        noteCount = noteCount,
        returnedNoteOffset = offset,
        requestedNoteCount = requestedNoteCount
    }

    local derivedPending = false
    local returnedNoteCount = requestedNoteCount
    if includeAttributes then
        local rawPhonemes = SV:getPhonemesForGroup(reference)
        local computedPhonemes = json.array()
        for index = firstIndex, math.min(lastIndex, #rawPhonemes) do
            computedPhonemes[#computedPhonemes + 1] = rawPhonemes[index]
        end
        local rawAttributes = SV:getComputedAttributesForGroup(reference)
        local computedAttributes = json.array()
        for index = firstIndex, math.min(lastIndex, #rawAttributes) do
            computedAttributes[#computedAttributes + 1] = sanitizeForJson(rawAttributes[index])
        end
        result.computedPhonemes = computedPhonemes
        result.phonemesPending =
            requestedNoteCount > 0 and #rawPhonemes < lastIndex
        result.computedAttributes = computedAttributes
        result.attributesPending =
            requestedNoteCount > 0 and #rawAttributes < lastIndex
        result.returnedPhonemeCount = #computedPhonemes
        result.returnedAttributeCount = #computedAttributes
        derivedPending = result.phonemesPending or result.attributesPending
        if derivedPending then
            returnedNoteCount = 0
        else
            returnedNoteCount = math.min(
                requestedNoteCount,
                #computedPhonemes,
                #computedAttributes
            )
        end
    end

    result.returnedNoteCount = returnedNoteCount
    result.hasMore = not derivedPending and lastIndex < noteCount
    result.page = {
        offset = offset,
        limit = limit,
        requestedCount = requestedNoteCount,
        returnedCount = returnedNoteCount,
        nextOffset = derivedPending
            and offset
            or (lastIndex < noteCount
                and offset + returnedNoteCount
                or JSON_NULL),
        retryOffset = derivedPending and offset or JSON_NULL
    }

    if isProvided(payload.pitchSample) then
        local sample = requireObject(payload.pitchSample, "pitchSample")
        local absoluteStart = requireInteger(sample.absoluteStart, "pitchSample.absoluteStart", 0)
        local interval = requireInteger(sample.interval, "pitchSample.interval", 1)
        local frames = requireInteger(sample.frames, "pitchSample.frames", 1, 10000)
        local rawPitch = SV:getComputedPitchForGroup(reference, absoluteStart, interval, frames)
        local computedPitch = json.array()
        if #rawPitch > 0 then
            for index = 1, frames do
                computedPitch[index] = rawPitch[index] == nil and JSON_NULL or rawPitch[index]
            end
        end
        result.pitchSample = {
            absoluteStart = absoluteStart,
            interval = interval,
            requestedFrames = frames,
            returnedFrames = #computedPitch,
            pending = #rawPitch == 0,
            values = computedPitch
        }
    end

    return result
end

function handlers.add_track(payload)
    payload = requireObject(payload, "payload")
    local project = getProject()
    local name = optionalString(payload.name, "name", false) or "New Track"
    local displayColor = optionalString(payload.displayColor, "displayColor", false)
    if displayColor then
        displayColor = normalizeDisplayColor(displayColor, "displayColor")
    end

    local track = SV:create("Track")
    track:setName(name)
    if displayColor then
        setDisplayColorVerified(track, displayColor, "displayColor")
    end

    createUndoRecord(project)
    local trackIndex = project:addTrack(track)
    if type(trackIndex) ~= "number" then
        trackIndex = project:getNumTracks()
    end
    local result = serializeTrackSummary(track, trackIndex)
    result.mainGroup = serializeMainGroupLocator(track, trackIndex)
    return result
end

function handlers.update_track(payload)
    payload = requireObject(payload, "payload")
    local project, track, trackIndex = resolveTrack(payload)
    validateTrackFingerprint(
        track,
        optionalString(payload.trackFingerprint, "trackFingerprint", false),
        trackIndex
    )
    local name = optionalString(payload.name, "name", false)
    local displayColor = optionalString(payload.displayColor, "displayColor", false)
    local bounced = optionalBoolean(payload.bounced, "bounced")
    if displayColor then
        displayColor = normalizeDisplayColor(displayColor, "displayColor")
    end
    if name == nil and displayColor == nil and bounced == nil then
        raiseBridgeError("INVALID_ARGUMENT", "At least one track field must be supplied")
    end

    local function applyUpdates(target)
        if name ~= nil then
            target:setName(name)
        end
        if displayColor ~= nil then
            setDisplayColorVerified(target, displayColor, "displayColor")
        end
        if bounced ~= nil then
            target:setBounced(bounced)
        end
    end

    local candidate = track:clone()
    local valid, validationError = pcall(function()
        applyUpdates(candidate)
    end)
    if not valid then
        if type(validationError) == "table" and getmetatable(validationError) == BRIDGE_ERROR_MT then
            error(validationError, 0)
        end
        raiseBridgeError("INVALID_ARGUMENT", "SynthV rejected the requested track changes", {
            cause = tostring(validationError)
        })
    end

    local before = serializeTrackSummary(track, trackIndex)
    local changedCount = 0
    if name ~= nil and before.name ~= name then
        changedCount = changedCount + 1
    end
    if displayColor ~= nil and before.displayColorArgb ~= displayColor then
        changedCount = changedCount + 1
    end
    if bounced ~= nil and before.bounced ~= bounced then
        changedCount = changedCount + 1
    end
    if changedCount == 0 then
        before.changedCount = 0
        before.alreadySatisfied = true
        before.undoRecordCount = 0
        before.verified = true
        return before
    end

    createUndoRecord(project)
    applyUpdates(track)
    local result = serializeTrackSummary(track, trackIndex)
    if name ~= nil and result.name ~= name then
        raiseBridgeError(
            "HOST_POSTCONDITION_FAILED",
            "SynthV did not retain the requested track name",
            { field = "name" }
        )
    end
    if displayColor ~= nil and result.displayColorArgb ~= displayColor then
        raiseBridgeError(
            "HOST_POSTCONDITION_FAILED",
            "SynthV did not retain the requested track display color",
            { field = "displayColor" }
        )
    end
    if bounced ~= nil and result.bounced ~= bounced then
        raiseBridgeError(
            "HOST_POSTCONDITION_FAILED",
            "SynthV did not retain the requested bounced state",
            { field = "bounced" }
        )
    end
    result.changedCount = changedCount
    result.undoRecordCount = 1
    result.verified = true
    return result
end

local function copyReferenceScriptData(sourceReference, targetReference)
    local keys = safeCall(function()
        return sourceReference:getScriptDataKeys()
    end, {})
    for index = 1, #keys do
        local key = keys[index]
        safeCall(function()
            targetReference:setScriptData(
                key,
                sanitizeForJson(sourceReference:getScriptData(key))
            )
        end)
    end
end

local function cloneReferenceWithIndependentTarget(sourceReference, targetGroup)
    local reference = SV:create("NoteGroupReference")
    reference:setTarget(targetGroup)
    reference:setTimeOffset(sourceReference:getTimeOffset())
    reference:setPitchOffset(sourceReference:getPitchOffset())
    safeCall(function()
        reference:setMuted(sourceReference:isMuted())
    end)
    reference:setVoice(sourceReference:getVoice())
    local duration = sourceReference:getDuration()
    if duration > 0 then
        safeCall(function()
            reference:setTimeRange(sourceReference:getOnset(), duration)
        end)
    end
    copyReferenceScriptData(sourceReference, reference)
    return reference
end

function handlers.clone_track(payload)
    payload = requireObject(payload, "payload")
    return executeCommandPipeline({
        action = "clone_track",
        freshRead = function()
            if isProvided(payload.deepCopy) then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "deepCopy is not accepted; use cloneIntent=isolated"
                )
            end
            local cloneIntent =
                requireString(payload.cloneIntent, "cloneIntent", false)
            if cloneIntent ~= "isolated" then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "cloneIntent must be isolated"
                )
            end
            local project, sourceTrack, sourceTrackIndex =
                resolveTrack(payload)
            validateTrackFingerprint(
                sourceTrack,
                optionalString(
                    payload.trackFingerprint,
                    "trackFingerprint",
                    false
                ),
                sourceTrackIndex
            )
            local state = {
                project = project,
                sourceTrack = sourceTrack,
                sourceTrackIndex = sourceTrackIndex,
                sourceTrackSnapshot =
                    CLONE_STATE.track(sourceTrack, sourceTrackIndex),
                sourceReferenceSnapshot =
                    snapshotCloneSourceReferences(sourceTrack),
                sourceGroups = {},
                sourceGroupsByUuid = {},
                cloneIntent = cloneIntent,
                name = optionalString(payload.name, "name", false),
                displayColor =
                    optionalString(payload.displayColor, "displayColor", false),
                bounced = optionalBoolean(payload.bounced, "bounced"),
                clearNotes =
                    optionalBoolean(payload.clearNotes, "clearNotes") or false,
                transposeSemitones = optionalInteger(
                    payload.transposeSemitones,
                    "transposeSemitones",
                    -127,
                    127,
                    0
                ),
                minimumPitch =
                    optionalInteger(payload.minimumPitch, "minimumPitch", 0, 127, 0),
                maximumPitch =
                    optionalInteger(payload.maximumPitch, "maximumPitch", 0, 127, 127),
                rangePolicy =
                    optionalString(payload.rangePolicy, "rangePolicy", false)
                        or "reject",
                gainDecibel =
                    optionalNumber(payload.gainDecibel, "gainDecibel", -24, 24),
                pan = optionalNumber(payload.pan, "pan", -1, 1),
                nonMainGroupPolicy =
                    optionalString(
                        payload.nonMainGroupPolicy,
                        "nonMainGroupPolicy",
                        false
                    ) or "reject",
                nonMainVocalGroupCount = 0
            }
            if state.displayColor then
                state.displayColor =
                    normalizeDisplayColor(state.displayColor, "displayColor")
            end
            if state.minimumPitch > state.maximumPitch then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "minimumPitch must not exceed maximumPitch"
                )
            end
            if state.rangePolicy ~= "reject"
                and state.rangePolicy ~= "octave" then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "rangePolicy must be reject or octave"
                )
            end
            if state.nonMainGroupPolicy ~= "reject"
                and state.nonMainGroupPolicy ~= "detach" then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "nonMainGroupPolicy must be reject or detach"
                )
            end
            for groupIndex = 1, sourceTrack:getNumGroups() do
                local sourceReference =
                    sourceTrack:getGroupReference(groupIndex)
                if sourceReference and not sourceReference:isInstrumental() then
                    if groupIndex > 1 then
                        state.nonMainVocalGroupCount =
                            state.nonMainVocalGroupCount + 1
                    end
                    local sourceGroup = sourceReference:getTarget()
                    local sourceUuid = sourceGroup:getUUID()
                    if state.sourceGroupsByUuid[sourceUuid] == nil then
                        local sourceState = {
                            group = sourceGroup,
                            reference = sourceReference,
                            groupUuid = sourceUuid,
                            referenceCount =
                                countGroupReferences(project, sourceGroup),
                            snapshot =
                                snapshotCloneSourceGroup(
                                    sourceGroup,
                                    sourceReference
                                )
                        }
                        state.sourceGroupsByUuid[sourceUuid] = sourceState
                        state.sourceGroups[#state.sourceGroups + 1] =
                            sourceState
                    end
                end
            end
            return state
        end,
        guard = function(state)
            if state.nonMainVocalGroupCount > 0
                and state.nonMainGroupPolicy ~= "detach" then
                raiseBridgeError(
                    "NON_MAIN_GROUP_CLONE_REQUIRES_POLICY",
                    "The source Track has non-main vocal Groups. Their content can be isolated, but SynthV's official scripting API cannot read, verify, or assign each Group's Vocal identity",
                    {
                        sourceTrackIndex = state.sourceTrackIndex,
                        nonMainVocalGroupCount =
                            state.nonMainVocalGroupCount,
                        requiredPolicy = "detach",
                        vocalReviewRequired = true
                    }
                )
            end
        end,
        preflight = function(state)
            local clonedTrack = state.sourceTrack:clone()
            if state.name ~= nil then clonedTrack:setName(state.name) end
            if state.displayColor ~= nil then
                setDisplayColorVerified(
                    clonedTrack,
                    state.displayColor,
                    "displayColor"
                )
            end
            if state.bounced ~= nil then
                clonedTrack:setBounced(state.bounced)
            end
            local sourceMainGroup =
                state.sourceTrack:getGroupReference(1):getTarget()
            local clonedMainGroup =
                clonedTrack:getGroupReference(1):getTarget()
            if clonedMainGroup:getUUID() == sourceMainGroup:getUUID() then
                raiseBridgeError(
                    "SHARED_MAIN_GROUP_CLONE",
                    "SynthV did not create an independent main Group for the cloned Track"
                )
            end
            local detachedGroupsBySourceUuid = {}
            local detachedGroups = {}
            local detachedReferenceCounts = {}
            local orderedReferences = {}
            for groupIndex = 2, state.sourceTrack:getNumGroups() do
                local sourceReference =
                    state.sourceTrack:getGroupReference(groupIndex)
                if sourceReference
                    and not sourceReference:isInstrumental() then
                    local sourceGroup = sourceReference:getTarget()
                    local sourceUuid = sourceGroup:getUUID()
                    local detachedGroup =
                        detachedGroupsBySourceUuid[sourceUuid]
                    if detachedGroup == nil then
                        detachedGroup = sourceGroup:clone()
                        if detachedGroup:getUUID() == sourceUuid then
                            raiseBridgeError(
                                "SHARED_GROUP_CLONE",
                                "SynthV did not assign a new UUID to an isolated library Note Group",
                                {
                                    groupIndex = groupIndex,
                                    groupUuid = sourceUuid
                                }
                            )
                        end
                        detachedGroupsBySourceUuid[sourceUuid] =
                            detachedGroup
                        detachedGroups[#detachedGroups + 1] =
                            detachedGroup
                        detachedReferenceCounts[sourceUuid] = 0
                    end
                    detachedReferenceCounts[sourceUuid] =
                        detachedReferenceCounts[sourceUuid] + 1
                    orderedReferences[#orderedReferences + 1] =
                        cloneReferenceWithIndependentTarget(
                            sourceReference,
                            detachedGroup
                        )
                else
                    local clonedReference =
                        clonedTrack:getGroupReference(groupIndex)
                    if clonedReference == nil
                        or not clonedReference:isInstrumental()
                        or makeReferenceFingerprint(clonedReference)
                            ~= makeReferenceFingerprint(sourceReference) then
                        raiseBridgeError(
                            "HOST_POSTCONDITION_FAILED",
                            "SynthV did not preserve an instrumental Reference while preparing the isolated Track clone",
                            {
                                sourceTrackIndex =
                                    state.sourceTrackIndex,
                                groupIndex = groupIndex
                            }
                        )
                    end
                    orderedReferences[#orderedReferences + 1] =
                        clonedReference
                end
            end
            for groupIndex = clonedTrack:getNumGroups(), 2, -1 do
                clonedTrack:removeGroupReference(groupIndex)
            end
            for index = 1, #orderedReferences do
                clonedTrack:addGroupReference(orderedReferences[index])
            end
            local targetGroups = { clonedMainGroup }
            local detachedExpectedReferenceCounts = {}
            for index = 1, #detachedGroups do
                targetGroups[#targetGroups + 1] = detachedGroups[index]
            end
            for sourceUuid, detachedGroup in pairs(
                detachedGroupsBySourceUuid
            ) do
                detachedExpectedReferenceCounts[detachedGroup:getUUID()] =
                    detachedReferenceCounts[sourceUuid]
            end
            local affectedNoteCount = 0
            for targetIndex = 1, #targetGroups do
                local clonedGroup = targetGroups[targetIndex]
                if state.clearNotes then
                    affectedNoteCount =
                        affectedNoteCount + clonedGroup:getNumNotes()
                    for noteIndex = clonedGroup:getNumNotes(), 1, -1 do
                        clonedGroup:removeNote(noteIndex)
                    end
                elseif state.transposeSemitones ~= 0 then
                    for noteIndex = 1, clonedGroup:getNumNotes() do
                        local note = clonedGroup:getNote(noteIndex)
                        local newPitch =
                            note:getPitch() + state.transposeSemitones
                        if state.rangePolicy == "octave" then
                            while newPitch < state.minimumPitch do
                                newPitch = newPitch + 12
                            end
                            while newPitch > state.maximumPitch do
                                newPitch = newPitch - 12
                            end
                        end
                        if newPitch < state.minimumPitch
                            or newPitch > state.maximumPitch
                            or newPitch < 0
                            or newPitch > 127 then
                            raiseBridgeError(
                                "PITCH_OUT_OF_RANGE",
                                "An isolated note would leave MIDI range 0..127",
                                {
                                    targetGroupIndex = targetIndex,
                                    noteIndex = noteIndex,
                                    originalPitch = note:getPitch(),
                                    requestedPitch = newPitch,
                                    minimumPitch = state.minimumPitch,
                                    maximumPitch = state.maximumPitch,
                                    rangePolicy = state.rangePolicy
                                }
                            )
                        end
                        note:setPitch(newPitch)
                        affectedNoteCount = affectedNoteCount + 1
                    end
                end
            end
            local clonedMixer = clonedTrack:getMixer()
            if state.gainDecibel ~= nil then
                clonedMixer:setGainDecibel(state.gainDecibel)
            end
            if state.pan ~= nil then clonedMixer:setPan(state.pan) end
            local expectedReferences = {}
            for groupIndex = 1, clonedTrack:getNumGroups() do
                local reference = clonedTrack:getGroupReference(groupIndex)
                local instrumental = reference:isInstrumental()
                expectedReferences[groupIndex] = {
                    instrumental = instrumental,
                    groupUuid =
                        instrumental
                            and JSON_NULL
                            or reference:getTarget():getUUID(),
                    fingerprint = makeReferenceFingerprint(reference)
                }
            end
            return {
                changedCount = 1,
                clonedTrack = clonedTrack,
                clonedMainGroup = clonedMainGroup,
                detachedGroups = detachedGroups,
                detachedExpectedReferenceCounts =
                    detachedExpectedReferenceCounts,
                expectedReferences = expectedReferences,
                affectedNoteCount = affectedNoteCount
            }
        end,
        alreadySatisfied = function()
            raiseBridgeError(
                "INTERNAL_ERROR",
                "A clone command cannot be already satisfied"
            )
        end,
        mutate = function(state, plan)
            for index = 1, #plan.detachedGroups do
                state.project:addNoteGroup(plan.detachedGroups[index])
            end
            plan.trackIndex = state.project:addTrack(plan.clonedTrack)
            if type(plan.trackIndex) ~= "number" then
                plan.trackIndex = state.project:getNumTracks()
            end
        end,
        verify = function(state, plan)
            local insertedTrack =
                state.project:getTrack(plan.trackIndex)
            local insertedMainReference =
                insertedTrack and insertedTrack:getGroupReference(1) or nil
            local insertedMainGroup =
                insertedMainReference
                    and not insertedMainReference:isInstrumental()
                    and insertedMainReference:getTarget()
                    or nil
            local sourceMainUuid =
                state.sourceTrack:getGroupReference(1):getTarget():getUUID()
            local valid = insertedTrack ~= nil
                and insertedMainGroup ~= nil
                and insertedTrack:getNumGroups()
                    == #plan.expectedReferences
                and insertedMainGroup:getUUID()
                    == plan.clonedMainGroup:getUUID()
                and insertedMainGroup:getUUID() ~= sourceMainUuid
                and countGroupReferences(state.project, insertedMainGroup) == 1
                and CLONE_STATE.track(
                    state.sourceTrack,
                    state.sourceTrackIndex
                ) == state.sourceTrackSnapshot
                and snapshotCloneSourceReferences(state.sourceTrack)
                    == state.sourceReferenceSnapshot
            for index = 1, #state.sourceGroups do
                local sourceState = state.sourceGroups[index]
                if countGroupReferences(state.project, sourceState.group)
                        ~= sourceState.referenceCount
                    or snapshotCloneSourceGroup(
                        sourceState.group,
                        sourceState.reference
                    ) ~= sourceState.snapshot then
                    valid = false
                end
            end
            for index = 1, #plan.detachedGroups do
                local detachedGroup = plan.detachedGroups[index]
                if detachedGroup:getUUID() == sourceMainUuid
                    or countGroupReferences(state.project, detachedGroup)
                        ~= (
                            plan.detachedExpectedReferenceCounts[
                                detachedGroup:getUUID()
                            ] or 1
                        ) then
                    valid = false
                end
            end
            for groupIndex = 1, #plan.expectedReferences do
                local expected = plan.expectedReferences[groupIndex]
                local insertedReference =
                    insertedTrack and insertedTrack
                        :getGroupReference(groupIndex)
                        or nil
                local insertedGroup =
                    insertedReference
                        and not insertedReference:isInstrumental()
                        and insertedReference:getTarget()
                        or nil
                if insertedReference == nil
                    or insertedReference:isInstrumental()
                        ~= expected.instrumental
                    or (
                        not expected.instrumental
                        and (
                            insertedGroup == nil
                            or insertedGroup:getUUID()
                                ~= expected.groupUuid
                        )
                    )
                    or makeReferenceFingerprint(insertedReference)
                        ~= expected.fingerprint then
                    valid = false
                end
            end
            if not valid then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not verify isolated Track ownership or an unchanged source",
                    {
                        sourceTrackIndex = state.sourceTrackIndex,
                        trackIndex = plan.trackIndex,
                        undoRequired = true
                    }
                )
            end
            local result =
                serializeTrackSummary(insertedTrack, plan.trackIndex)
            result.mainGroup =
                serializeMainGroupLocator(insertedTrack, plan.trackIndex)
            result.cloneIntent = state.cloneIntent
            result.sourceTrackIndex = state.sourceTrackIndex
            result.clearNotes = state.clearNotes
            result.transposeSemitones = state.transposeSemitones
            result.affectedNoteCount = plan.affectedNoteCount
            result.voiceRange = {
                minimumPitch = state.minimumPitch,
                maximumPitch = state.maximumPitch
            }
            result.rangePolicy = state.rangePolicy
            result.nonMainGroupPolicy = state.nonMainGroupPolicy
            result.detachedGroupCount = #plan.detachedGroups
            result.independentGroupsVerified = true
            result.sourceSnapshotVerified = true
            result.nonMainVocalReviewRequired =
                #plan.detachedGroups > 0
            result.manualReviewWarnings = json.array()
            if #plan.detachedGroups > 0 then
                result.manualReviewWarnings[1] = {
                    code = "NON_MAIN_VOCAL_REVIEW_REQUIRED",
                    groupCount = #plan.detachedGroups,
                    message =
                        "Review each detached non-main Group Vocal in SynthV; the official scripting API cannot read or verify Vocal identity."
                }
            end
            result.mixer = serializeMixer(insertedTrack)
            return result
        end
    })
end

local TRACK_SHELL_AUTOMATION_PARAMETERS =
    CLONE_STATE.automationParameters

function handlers.clone_track_shell(payload)
    payload = requireObject(payload, "payload")
    return executeCommandPipeline({
        action = "clone_track_shell",
        freshRead = function()
            if isProvided(payload.deepCopy) then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "deepCopy is not accepted; use cloneIntent=shell"
                )
            end
            local cloneIntent =
                requireString(payload.cloneIntent, "cloneIntent", false)
            if cloneIntent ~= "shell" then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "cloneIntent must be shell"
                )
            end
            local project, sourceTrack, sourceTrackIndex =
                resolveTrack(payload)
            validateTrackFingerprint(
                sourceTrack,
                optionalString(
                    payload.trackFingerprint,
                    "trackFingerprint",
                    false
                ),
                sourceTrackIndex
            )
            local sourceMainReference =
                sourceTrack:getGroupReference(1)
            local sourceMainGroup = sourceMainReference:getTarget()
            local name =
                optionalString(payload.name, "name", false)
                    or (sourceTrack:getName() .. " Vocal Shell")
            local displayColor =
                optionalString(payload.displayColor, "displayColor", false)
            if displayColor then
                displayColor =
                    normalizeDisplayColor(displayColor, "displayColor")
            end
            return {
                project = project,
                sourceTrack = sourceTrack,
                sourceTrackIndex = sourceTrackIndex,
                sourceTrackSnapshot =
                    CLONE_STATE.track(sourceTrack, sourceTrackIndex),
                sourceReferenceSnapshot =
                    snapshotCloneSourceReferences(sourceTrack),
                sourceMainReference = sourceMainReference,
                sourceMainGroup = sourceMainGroup,
                sourceMainReferenceCount =
                    countGroupReferences(project, sourceMainGroup),
                sourceGroupSnapshot =
                    snapshotCloneSourceGroup(
                        sourceMainGroup,
                        sourceMainReference
                    ),
                sourceVoiceSnapshot =
                    json.encode(
                        sanitizeForJson(sourceMainReference:getVoice())
                    ),
                cloneIntent = cloneIntent,
                name = name,
                groupName =
                    optionalString(payload.groupName, "groupName", false)
                        or name,
                displayColor = displayColor,
                bounced =
                    optionalBoolean(payload.bounced, "bounced") or false,
                copyMixer =
                    optionalBoolean(payload.copyMixer, "copyMixer") or false
            }
        end,
        preflight = function(state)
            local clonedTrack = state.sourceTrack:clone()
            clonedTrack:setName(state.name)
            clonedTrack:setBounced(state.bounced)
            if state.displayColor then
                setDisplayColorVerified(
                    clonedTrack,
                    state.displayColor,
                    "displayColor"
                )
            end
            local removedGroupReferenceCount =
                clonedTrack:getNumGroups() - 1
            for groupIndex = clonedTrack:getNumGroups(), 2, -1 do
                clonedTrack:removeGroupReference(groupIndex)
            end
            local mainReference =
                clonedTrack:getGroupReference(1)
            local mainGroup = mainReference:getTarget()
            if mainGroup:getUUID()
                == state.sourceMainGroup:getUUID() then
                raiseBridgeError(
                    "SHARED_MAIN_GROUP_CLONE",
                    "SynthV did not create an independent main Group for the Vocal template Track"
                )
            end
            mainGroup:setName(state.groupName)
            local clearedNoteCount = mainGroup:getNumNotes()
            for noteIndex = mainGroup:getNumNotes(), 1, -1 do
                mainGroup:removeNote(noteIndex)
            end
            local clearedPitchControlCount = CLONE_STATE.requireState(function()
                return mainGroup:getNumPitchControls()
            end, "NoteGroup.getNumPitchControls")
            for pitchControlIndex = clearedPitchControlCount, 1, -1 do
                mainGroup:removePitchControl(pitchControlIndex)
            end
            local automationNames = {}
            local seenAutomationNames = {}
            local function addAutomationName(parameter)
                if not seenAutomationNames[parameter] then
                    seenAutomationNames[parameter] = true
                    automationNames[#automationNames + 1] = parameter
                end
            end
            for index = 1, #TRACK_SHELL_AUTOMATION_PARAMETERS do
                addAutomationName(
                    TRACK_SHELL_AUTOMATION_PARAMETERS[index]
                )
            end
            local sourceVoice = CLONE_STATE.requireState(function()
                return state.sourceMainReference:getVoice()
            end, "NoteGroupReference.getVoice")
            if type(sourceVoice.vocalModeParams) == "table" then
                for vocalModeName, _value in pairs(
                    sourceVoice.vocalModeParams
                ) do
                    addAutomationName(
                        "vocalMode_" .. tostring(vocalModeName)
                    )
                end
            end
            local clearedAutomationPointCount = 0
            local clearedAutomationParameters = json.array()
            for index = 1, #automationNames do
                local parameter = automationNames[index]
                local automation = CLONE_STATE.requireState(function()
                    return mainGroup:getParameter(parameter)
                end, "NoteGroup.getParameter(" .. parameter .. ")")
                local points = CLONE_STATE.requireState(function()
                    return automation:getAllPoints()
                end, "Automation.getAllPoints(" .. parameter .. ")")
                clearedAutomationPointCount =
                    clearedAutomationPointCount + #points
                automation:removeAll()
                clearedAutomationParameters[
                    #clearedAutomationParameters + 1
                ] = parameter
            end
            local mixer = clonedTrack:getMixer()
            if not state.copyMixer then
                mixer:setGainDecibel(0)
                mixer:setPan(0)
                mixer:setMuted(false)
                mixer:setSolo(false)
            end
            return {
                changedCount = 1,
                clonedTrack = clonedTrack,
                mainReference = mainReference,
                mainGroup = mainGroup,
                automationNames = automationNames,
                removedGroupReferenceCount =
                    removedGroupReferenceCount,
                clearedNoteCount = clearedNoteCount,
                clearedPitchControlCount =
                    clearedPitchControlCount,
                clearedAutomationPointCount =
                    clearedAutomationPointCount,
                clearedAutomationParameters =
                    clearedAutomationParameters
            }
        end,
        alreadySatisfied = function()
            raiseBridgeError(
                "INTERNAL_ERROR",
                "A clone command cannot be already satisfied"
            )
        end,
        mutate = function(state, plan)
            plan.trackIndex = state.project:addTrack(plan.clonedTrack)
            if type(plan.trackIndex) ~= "number" then
                plan.trackIndex = state.project:getNumTracks()
            end
        end,
        verify = function(state, plan)
            local insertedTrack =
                state.project:getTrack(plan.trackIndex)
            local insertedReference =
                insertedTrack and insertedTrack:getGroupReference(1) or nil
            local insertedGroup =
                insertedReference
                    and not insertedReference:isInstrumental()
                    and insertedReference:getTarget()
                    or nil
            local automationEmpty = true
            local pitchControlsEmpty = false
            if insertedGroup ~= nil then
                pitchControlsEmpty =
                    CLONE_STATE.requireState(function()
                        return insertedGroup:getNumPitchControls()
                    end, "NoteGroup.getNumPitchControls") == 0
                for index = 1, #plan.automationNames do
                    local parameter = plan.automationNames[index]
                    local automation = CLONE_STATE.requireState(function()
                        return insertedGroup:getParameter(parameter)
                    end, "NoteGroup.getParameter(" .. parameter .. ")")
                    local points = CLONE_STATE.requireState(function()
                        return automation:getAllPoints()
                    end, "Automation.getAllPoints(" .. parameter .. ")")
                    if #points ~= 0 then
                        automationEmpty = false
                    end
                end
            end
            local valid = insertedTrack ~= nil
                and insertedGroup ~= nil
                and insertedTrack:getNumGroups() == 1
                and insertedGroup:getUUID() == plan.mainGroup:getUUID()
                and insertedGroup:getUUID()
                    ~= state.sourceMainGroup:getUUID()
                and insertedGroup:getNumNotes() == 0
                and pitchControlsEmpty
                and automationEmpty
                and countGroupReferences(state.project, insertedGroup) == 1
                and countGroupReferences(
                    state.project,
                    state.sourceMainGroup
                ) == state.sourceMainReferenceCount
                and snapshotCloneSourceGroup(
                    state.sourceMainGroup,
                    state.sourceMainReference
                ) == state.sourceGroupSnapshot
                and CLONE_STATE.track(
                    state.sourceTrack,
                    state.sourceTrackIndex
                ) == state.sourceTrackSnapshot
                and snapshotCloneSourceReferences(state.sourceTrack)
                    == state.sourceReferenceSnapshot
            if not valid then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "The Vocal template Track was created but its shell or source isolation could not be verified",
                    {
                        trackIndex = plan.trackIndex,
                        undoRequired = true
                    }
                )
            end
            local clonedVoiceSnapshot =
                json.encode(
                    sanitizeForJson(insertedReference:getVoice())
                )
            local result =
                serializeTrackSummary(insertedTrack, plan.trackIndex)
            result.mainGroup =
                serializeMainGroupLocator(insertedTrack, plan.trackIndex)
            result.cloneIntent = state.cloneIntent
            result.sourceTrackIndex = state.sourceTrackIndex
            result.vocalInheritance =
                "hostTrackClone-unverifiedIdentity"
            result.voicePropertiesMatched =
                clonedVoiceSnapshot == state.sourceVoiceSnapshot
            result.vocalIdentityReadable = false
            result.removedGroupReferenceCount =
                plan.removedGroupReferenceCount
            result.clearedNoteCount = plan.clearedNoteCount
            result.clearedPitchControlCount =
                plan.clearedPitchControlCount
            result.clearedAutomationPointCount =
                plan.clearedAutomationPointCount
            result.clearedAutomationParameters =
                plan.clearedAutomationParameters
            result.copyMixer = state.copyMixer
            result.sourceSnapshotVerified = true
            result.targetAssociationVerified = true
            result.targetReferenceCount = 1
            result.verifiedEmptyShell = true
            return result
        end
    })
end

function handlers.create_harmony_track(payload)
    payload = requireObject(payload, "payload")
    local sourceTrackIndex = requireInteger(payload.sourceTrackIndex, "sourceTrackIndex", 1)
    local sourceTrackFingerprint =
        requireString(payload.sourceTrackFingerprint, "sourceTrackFingerprint", false)
    local intervalSemitones =
        requireInteger(payload.intervalSemitones, "intervalSemitones", -36, 36)
    if intervalSemitones == 0 then
        raiseBridgeError("INVALID_ARGUMENT", "intervalSemitones must not be zero")
    end
    local direction = intervalSemitones > 0 and "+" or ""
    local result = handlers.clone_track({
        cloneIntent = "isolated",
        trackIndex = sourceTrackIndex,
        trackFingerprint = sourceTrackFingerprint,
        name = optionalString(payload.name, "name", false)
            or ("Harmony " .. direction .. tostring(intervalSemitones)),
        displayColor = payload.displayColor,
        transposeSemitones = intervalSemitones,
        minimumPitch = optionalInteger(payload.minimumPitch, "minimumPitch", 0, 127, 0),
        maximumPitch = optionalInteger(payload.maximumPitch, "maximumPitch", 0, 127, 127),
        rangePolicy = optionalString(payload.rangePolicy, "rangePolicy", false) or "octave",
        nonMainGroupPolicy =
            optionalString(payload.nonMainGroupPolicy, "nonMainGroupPolicy", false)
                or "reject",
        gainDecibel = optionalNumber(payload.gainDecibel, "gainDecibel", -24, 24),
        pan = optionalNumber(payload.pan, "pan", -1, 1)
    })
    result.semanticAction = "create_harmony_track"
    result.intervalSemitones = intervalSemitones
    return result
end

function handlers.delete_track(payload)
    payload = requireObject(payload, "payload")
    local project, track, trackIndex = resolveTrack(payload)
    validateTrackFingerprint(
        track,
        optionalString(payload.trackFingerprint, "trackFingerprint", false),
        trackIndex
    )
    if project:getNumTracks() <= 1 then
        raiseBridgeError("FINAL_TRACK", "The project's final track cannot be deleted")
    end

    local trackCountBefore = project:getNumTracks()
    local previousFingerprint = trackIndex > 1
        and makeTrackFingerprint(project:getTrack(trackIndex - 1))
        or nil
    local nextFingerprint = trackIndex < trackCountBefore
        and makeTrackFingerprint(project:getTrack(trackIndex + 1))
        or nil
    local deletedTrack = serializeTrackSummary(track, trackIndex)
    createUndoRecord(project)
    project:removeTrack(trackIndex)
    local trackCountAfter = project:getNumTracks()
    if trackCountAfter ~= trackCountBefore - 1 then
        raiseUndoRequiredPostconditionError(
            "delete_track",
            "SynthV did not remove exactly one Track",
            { trackIndex = trackIndex }
        )
    end
    if previousFingerprint ~= nil
        and makeTrackFingerprint(project:getTrack(trackIndex - 1))
            ~= previousFingerprint then
        raiseUndoRequiredPostconditionError(
            "delete_track",
            "SynthV changed the Track preceding the deleted Track",
            { trackIndex = trackIndex }
        )
    end
    if nextFingerprint ~= nil
        and makeTrackFingerprint(project:getTrack(trackIndex))
            ~= nextFingerprint then
        raiseUndoRequiredPostconditionError(
            "delete_track",
            "SynthV did not preserve Track order after deletion",
            { trackIndex = trackIndex }
        )
    end
    return {
        deletedTrack = deletedTrack,
        trackCount = trackCountAfter,
        changedCount = 1,
        undoRecordCount = 1,
        verified = true
    }
end

function handlers.update_group(payload)
    payload = requireObject(payload, "payload")
    local project, _track, trackIndex, reference, group, groupIndex = resolveReference(payload)
    validateReferenceFingerprint(
        reference,
        optionalString(payload.referenceFingerprint, "referenceFingerprint", false),
        trackIndex,
        groupIndex
    )
    local name = optionalString(payload.name, "name", false)
    local muted = optionalBoolean(payload.muted, "muted")
    local timeOffset = optionalInteger(payload.timeOffset, "timeOffset", 0)
    local pitchOffset = optionalInteger(payload.pitchOffset, "pitchOffset", -127, 127)
    local voice = isProvided(payload.voice) and requireObject(payload.voice, "voice") or nil
    local timeRange = nil
    if isProvided(payload.timeRange) then
        local rawRange = requireObject(payload.timeRange, "timeRange")
        timeRange = {
            onset = requireInteger(rawRange.onset, "timeRange.onset", 0),
            duration = requireInteger(rawRange.duration, "timeRange.duration", 1)
        }
    end
    local scaleRequested = isProvided(payload.scale)
    if name == nil and muted == nil and timeOffset == nil and pitchOffset == nil and voice == nil and timeRange == nil and not scaleRequested then
        raiseBridgeError("INVALID_ARGUMENT", "At least one group field must be supplied")
    end
    if reference:isInstrumental() and name ~= nil then
        raiseBridgeError("INVALID_ARGUMENT", "Instrumental references do not expose a note-group name")
    end
    if reference:isInstrumental() and scaleRequested then
        raiseBridgeError("INVALID_ARGUMENT", "Instrumental references do not expose a note-group scale")
    end
    local scale = scaleRequested and HOST_2_3.prepareGroupScale(payload.scale, group) or nil
    if reference:isInstrumental() and voice ~= nil then
        raiseBridgeError("INVALID_ARGUMENT", "Instrumental references do not expose vocal voice properties")
    end

    local voicePlan = runtimeState.prepareReferenceVoice(reference, voice)
    local before = serializeGroup(reference, groupIndex, 0, 0)
    local voiceChanged = voicePlan and not voicePlan.matches(before.voice)
    local function applyReferenceUpdates(target)
        if muted ~= nil then
            target:setMuted(muted)
        end
        if timeOffset ~= nil then
            target:setTimeOffset(timeOffset)
        end
        if pitchOffset ~= nil then
            target:setPitchOffset(pitchOffset)
        end
        if timeRange ~= nil then
            target:setTimeRange(timeRange.onset, timeRange.duration)
        end
        if voiceChanged then
            target:setVoice(voicePlan.update)
        end
    end

    local referenceCandidate = reference:clone()
    local groupCandidate = group and group:clone() or nil
    local valid, validationError = pcall(function()
        applyReferenceUpdates(referenceCandidate)
        if name ~= nil and groupCandidate then
            groupCandidate:setName(name)
        end
    end)
    if not valid then
        raiseBridgeError("INVALID_ARGUMENT", "SynthV rejected the requested group changes", {
            cause = tostring(validationError)
        })
    end

    local changedCount = 0
    if name ~= nil and before.name ~= name then
        changedCount = changedCount + 1
    end
    if muted ~= nil and before.muted ~= muted then
        changedCount = changedCount + 1
    end
    if timeOffset ~= nil and timeRange == nil and before.timeOffset ~= timeOffset then
        changedCount = changedCount + 1
    end
    if pitchOffset ~= nil and before.pitchOffset ~= pitchOffset then
        changedCount = changedCount + 1
    end
    if timeRange ~= nil then
        changedCount = changedCount + 1
    end
    if voiceChanged then
        changedCount = changedCount + 1
    end
    if scale ~= nil
        and (before.scale == nil
            or before.scale.root ~= scale.root
            or before.scale.type ~= scale.type) then
        changedCount = changedCount + 1
    end
    if changedCount == 0 then
        return {
            trackIndex = trackIndex,
            group = before,
            changedCount = 0,
            alreadySatisfied = true,
            undoRecordCount = 0,
            verified = true
        }
    end

    createUndoRecord(project)
    local applied, applyError = pcall(applyReferenceUpdates, reference)
    if not applied then
        raiseUndoRequiredExecutionError("update_group", applyError)
    end
    if name ~= nil and group then
        group:setName(name)
    end
    if scale ~= nil then
        group:setScale({ root = scale.root, type = scale.type })
    end
    local observed = serializeGroup(reference, groupIndex, 0, 0)
    if voicePlan and not voicePlan.matches(observed.voice) then
        raiseUndoRequiredPostconditionError(
            "update_group", "SynthV did not retain the requested Group voice properties", { field = "voice" }
        )
    end
    if name ~= nil and observed.name ~= name then
        raiseBridgeError(
            "HOST_POSTCONDITION_FAILED",
            "SynthV did not retain the requested Group name",
            { field = "name" }
        )
    end
    if scale ~= nil
        and (observed.scale == nil
            or observed.scale.root ~= scale.root
            or observed.scale.type ~= scale.type) then
        raiseBridgeError(
            "HOST_POSTCONDITION_FAILED",
            "SynthV did not retain the requested Group scale",
            { field = "scale" }
        )
    end
    if muted ~= nil and observed.muted ~= muted then
        raiseBridgeError(
            "HOST_POSTCONDITION_FAILED",
            "SynthV did not retain the requested Group mute state",
            { field = "muted" }
        )
    end
    if timeOffset ~= nil and timeRange == nil and observed.timeOffset ~= timeOffset then
        raiseBridgeError(
            "HOST_POSTCONDITION_FAILED",
            "SynthV did not retain the requested Group time offset",
            { field = "timeOffset" }
        )
    end
    if pitchOffset ~= nil and observed.pitchOffset ~= pitchOffset then
        raiseBridgeError(
            "HOST_POSTCONDITION_FAILED",
            "SynthV did not retain the requested Group pitch offset",
            { field = "pitchOffset" }
        )
    end
    return {
        trackIndex = trackIndex,
        group = observed,
        changedCount = changedCount,
        undoRecordCount = 1,
        verified = true
    }
end

function handlers.set_group_voice(payload)
    payload = requireObject(payload, "payload")
    local project, _track, trackIndex, reference, _group, groupIndex = resolveGroup(payload)
    local expectedFingerprint = requireString(
        payload.referenceFingerprint,
        "referenceFingerprint",
        false
    )
    validateReferenceFingerprint(reference, expectedFingerprint, trackIndex, groupIndex)
    validateCurrentEditorGroupGuard(payload, reference, reference:getTarget())
    local voiceUpdate, checks, expectedVocalModes, allowAdditionalVocalModes =
        prepareGroupVoiceUpdate(reference, payload)

    createUndoRecord(project)
    local applied, applyError = pcall(function()
        reference:setVoice(voiceUpdate)
    end)
    if not applied then
        raiseBridgeError("HOST_WRITE_FAILED", "SynthV rejected a prevalidated group voice update", {
            cause = tostring(applyError)
        })
    end
    local updatedVoice = safeCall(function()
        return reference:getVoice()
    end, nil)
    verifyGroupVoiceChecks(updatedVoice, checks, "HOST_POSTCONDITION_FAILED")
    verifyVocalModeSnapshot(
        updatedVoice,
        expectedVocalModes,
        "HOST_POSTCONDITION_FAILED",
        allowAdditionalVocalModes
    )
    local result = serializeGroupVoice(reference, trackIndex, groupIndex)
    result.selectionContext = getTargetSelectionContext(reference, reference:getTarget())
    return result
end

function handlers.copy_group_voice(payload)
    payload = requireObject(payload, "payload")
    local copyParameters =
        optionalBoolean(payload.copyParameters, "copyParameters")
    if copyParameters == nil then
        copyParameters = true
    end
    local copyVocalModes =
        optionalBoolean(payload.copyVocalModes, "copyVocalModes")
    if copyVocalModes == nil then
        copyVocalModes = true
    end
    if not copyParameters and not copyVocalModes then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "At least one of copyParameters or copyVocalModes must be true"
        )
    end
    local _sourceProject, _sourceTrack, sourceTrackIndex, sourceReference,
        _sourceGroup, sourceGroupIndex =
        resolveGroup({
            trackIndex = payload.sourceTrackIndex,
            groupIndex = payload.sourceGroupIndex,
            groupUuid = payload.sourceGroupUuid
        })
    local _targetProject, _targetTrack, targetTrackIndex, targetReference,
        _targetGroup, targetGroupIndex =
        resolveGroup({
            trackIndex = payload.trackIndex,
            groupIndex = payload.groupIndex,
            groupUuid = payload.groupUuid
        })
    local sourceVoice = CLONE_STATE.requireState(function()
        return sourceReference:getVoice()
    end, "NoteGroupReference.getVoice")
    if type(sourceVoice) ~= "table" then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            "The source Group did not return readable Voice properties"
        )
    end

    local parameters = {}
    local parameterCount = 0
    if copyParameters then
        for publicName, definition in pairs(GROUP_VOICE_PARAMETERS) do
            local value = sourceVoice[definition.hostKey]
            if type(value) == "number" then
                parameters[publicName] = value
                parameterCount = parameterCount + 1
            end
        end
    end

    local vocalModes = json.array()
    if copyVocalModes and type(sourceVoice.vocalModeParams) == "table" then
        local modeNames = {}
        for modeName, _value in pairs(sourceVoice.vocalModeParams) do
            modeNames[#modeNames + 1] = modeName
        end
        table.sort(modeNames)
        for index = 1, #modeNames do
            local modeName = modeNames[index]
            local mode = sourceVoice.vocalModeParams[modeName]
            if type(mode) == "table" then
                local update = { name = modeName }
                if type(mode.pitch) == "number" then
                    update.pitch = mode.pitch
                end
                if type(mode.timbre) == "number" then
                    update.timbre = mode.timbre
                end
                if type(mode.pronunciation) == "number" then
                    update.pronunciation = mode.pronunciation
                end
                if update.pitch ~= nil
                    or update.timbre ~= nil
                    or update.pronunciation ~= nil then
                    vocalModes[#vocalModes + 1] = update
                end
            end
        end
    end

    if next(parameters) == nil and #vocalModes == 0 then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "The source Group has no documented Voice parameters or Vocal Modes to copy"
        )
    end

    local targetPayload = {
        trackIndex = targetTrackIndex,
        groupIndex = targetGroupIndex,
        referenceFingerprint = requireString(
            payload.referenceFingerprint,
            "referenceFingerprint",
            false
        )
    }
    if parameterCount ~= 0 then
        targetPayload.parameters = parameters
    end
    if #vocalModes ~= 0 then
        targetPayload.vocalModes = vocalModes
    end
    local result = handlers.set_group_voice(targetPayload)
    result.semanticAction = "copy_group_voice"
    result.sourceTrackIndex = sourceTrackIndex
    result.sourceGroupIndex = sourceGroupIndex
    result.targetTrackIndex = targetTrackIndex
    result.targetGroupIndex = targetGroupIndex
    result.copiedParameterCount = parameterCount
    result.copiedVocalModeCount = #vocalModes
    result.voicebankIdentityReadable = false
    result.manualVoicebankSelectionRequired = true
    result.manualReviewWarnings = json.array({
        {
            code = "VOICE_COPY_MERGE_ONLY",
            message = "Copies only stored source parameters and Vocal Mode axes; target values absent from the source are preserved."
        },
        {
            code = "MANUAL_VOICEBANK_SELECTION_REQUIRED",
            message = "Select and review the target voicebank manually in SynthV; this action cannot read or change singer identity."
        }
    })
    return result
end

function handlers.delete_group_reference(payload)
    payload = requireObject(payload, "payload")
    local project, track, trackIndex, reference, _group, groupIndex = resolveReference(payload)
    validateReferenceFingerprint(
        reference,
        optionalString(payload.referenceFingerprint, "referenceFingerprint", false),
        trackIndex,
        groupIndex
    )
    if groupIndex == 1 or reference:isMain() then
        raiseBridgeError("MAIN_GROUP", "A track's main group reference cannot be removed")
    end
    local groupCountBefore = track:getNumGroups()
    local previousFingerprint = groupIndex > 1
        and makeReferenceFingerprint(track:getGroupReference(groupIndex - 1))
        or nil
    local nextFingerprint = groupIndex < groupCountBefore
        and makeReferenceFingerprint(track:getGroupReference(groupIndex + 1))
        or nil
    local deletedGroup = serializeGroup(reference, groupIndex, 0, 0)
    createUndoRecord(project)
    track:removeGroupReference(groupIndex)
    local groupCountAfter = track:getNumGroups()
    if groupCountAfter ~= groupCountBefore - 1 then
        raiseUndoRequiredPostconditionError(
            "delete_group_reference",
            "SynthV did not remove exactly one Group Reference",
            { trackIndex = trackIndex, groupIndex = groupIndex }
        )
    end
    if previousFingerprint ~= nil
        and makeReferenceFingerprint(track:getGroupReference(groupIndex - 1))
            ~= previousFingerprint then
        raiseUndoRequiredPostconditionError(
            "delete_group_reference",
            "SynthV changed the Group Reference preceding the deletion",
            { trackIndex = trackIndex, groupIndex = groupIndex }
        )
    end
    if nextFingerprint ~= nil
        and makeReferenceFingerprint(track:getGroupReference(groupIndex))
            ~= nextFingerprint then
        raiseUndoRequiredPostconditionError(
            "delete_group_reference",
            "SynthV did not preserve Group Reference order after deletion",
            { trackIndex = trackIndex, groupIndex = groupIndex }
        )
    end
    return {
        trackIndex = trackIndex,
        deletedGroup = deletedGroup,
        track = serializeTrackSummary(track, trackIndex),
        changedCount = 1,
        undoRecordCount = 1,
        verified = true
    }
end

function handlers.add_notes(payload)
    payload = requireObject(payload, "payload")
    local project, track, trackIndex, reference, group, groupIndex = resolveGroup(payload)
    local noteInputs = requireArray(payload.notes, "notes", 1, 512)
    local grouping = optionalString(payload.grouping, "grouping", false) or "target"
    if grouping ~= "target" and grouping ~= "ensureNonMain" then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "grouping must be target or ensureNonMain",
            { grouping = grouping }
        )
    end
    local groupName = optionalString(payload.groupName, "groupName", false)
    if groupName ~= nil and (grouping ~= "ensureNonMain" or not reference:isMain()) then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "groupName is only valid when ensureNonMain creates a group from a main-group target"
        )
    end
    -- SynthV 2.3.0 raises "notes cannot be added to a track's main group" from
    -- NoteGroup:addNote; reject before opening an empty Undo record.
    if grouping == "target"
        and reference:isMain()
        and (tonumber(HOST_INFO.hostVersionNumber) or 0) >= HOST_2_3.versionNumber then
        raiseBridgeError(
            "UNSUPPORTED_HOST_CAPABILITY",
            "This SynthV host does not allow notes in a track's main group; use grouping=ensureNonMain",
            {
                capability = "NoteGroup.addNote.mainGroup",
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                requiredGrouping = "ensureNonMain"
            }
        )
    end
    local prepared = {}

    for index = 1, #noteInputs do
        prepared[#prepared + 1] = createNoteFromInput(noteInputs[index], "notes[" .. index .. "]")
    end

    local createdGroup = false
    local libraryIndex = nil
    if grouping == "ensureNonMain" and reference:isMain() then
        local detachedGroup = SV:create("NoteGroup")
        detachedGroup:setName(groupName or "Inserted Notes")
        for index = 1, #prepared do
            detachedGroup:addNote(prepared[index])
        end

        local detachedReference = SV:create("NoteGroupReference")
        detachedReference:setTarget(detachedGroup)
        detachedReference:setTimeOffset(reference:getTimeOffset())
        detachedReference:setPitchOffset(reference:getPitchOffset())
        detachedReference:setMuted(reference:isMuted())
        detachedReference:setVoice(reference:getVoice())

        createUndoRecord(project)
        libraryIndex = project:addNoteGroup(detachedGroup)
        if type(libraryIndex) ~= "number" then
            libraryIndex = detachedGroup:getIndexInParent()
        end
        groupIndex = track:addGroupReference(detachedReference)
        if type(groupIndex) ~= "number" then
            groupIndex = detachedReference:getIndexInParent()
        end
        group = detachedGroup
        reference = detachedReference
        createdGroup = true
    else
        createUndoRecord(project)
        for index = 1, #prepared do
            group:addNote(prepared[index])
        end
    end

    local notes = json.array()
    for index = 1, #prepared do
        local note = prepared[index]
        notes[#notes + 1] = serializeNote(group, reference, note, note:getIndexInParent())
    end
    return {
        trackIndex = trackIndex,
        groupIndex = groupIndex,
        groupUuid = group:getUUID(),
        referenceFingerprint = makeReferenceFingerprint(reference),
        grouping = createdGroup and "createdNonMain" or "target",
        createdGroup = createdGroup,
        libraryIndex = libraryIndex or JSON_NULL,
        addedCount = #notes,
        notes = notes
    }
end

function handlers.edit_notes(payload)
    payload = requireObject(payload, "payload")
    return executeCommandPipeline({
        action = "edit_notes",
        freshRead = function()
            local project, _track, trackIndex, reference, group, groupIndex =
                resolveGroup(payload)
            local edits = requireArray(payload.edits, "edits", 1, 512)
            local groupUuid = group:getUUID()
            local expectedContent =
                runtimeState.snapshotNoteContent(group)
            local prepared = {}
            local seen = {}
            local changedCount = 0

            for index = 1, #edits do
                local path = "edits[" .. index .. "]"
                local edit = requireObject(edits[index], path)
                local noteIndex = requireInteger(
                    edit.noteIndex,
                    path .. ".noteIndex",
                    1,
                    group:getNumNotes()
                )
                if seen[noteIndex] then
                    raiseBridgeError(
                        "INVALID_ARGUMENT",
                        "The same noteIndex appears more than once",
                        { noteIndex = noteIndex }
                    )
                end
                seen[noteIndex] = true
                local fingerprint = requireString(
                    edit.fingerprint,
                    path .. ".fingerprint",
                    false
                )
                local note = validateFingerprint(group, noteIndex, fingerprint)
                local changesPath = path .. ".changes"
                local changes =
                    prepareNoteChanges(note, edit.changes, changesPath)
                local candidate = note:clone()
                applyPreparedNoteChanges(candidate, changes, changesPath)
                local beforeContent =
                    runtimeState.makeNoteContentFingerprint(groupUuid, note)
                local expectedAfter =
                    runtimeState.makeNoteContentFingerprint(
                        groupUuid,
                        candidate
                    )
                local effective = beforeContent ~= expectedAfter
                if effective then
                    changedCount = changedCount + 1
                    -- The snapshot is sorted below after replacing the original
                    -- note-owned content at its pre-write index.
                    for contentIndex = 1, #expectedContent do
                        if expectedContent[contentIndex] == beforeContent then
                            expectedContent[contentIndex] = expectedAfter
                            break
                        end
                    end
                end
                prepared[#prepared + 1] = {
                    note = note,
                    noteIndex = noteIndex,
                    changes = changes,
                    path = changesPath,
                    effective = effective,
                    expectedAfter = expectedAfter
                }
            end
            table.sort(expectedContent)
            return {
                project = project,
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = groupUuid,
                reference = reference,
                group = group,
                prepared = prepared,
                changedCount = changedCount,
                expectedContent = expectedContent
            }
        end,
        preflight = function(state)
            return {
                changedCount = state.changedCount
            }
        end,
        alreadySatisfied = function(state, _plan)
            return {
                trackIndex = state.trackIndex,
                groupIndex = state.groupIndex,
                groupUuid = state.groupUuid,
                editedCount = 0,
                notes = json.array(),
                verified = true,
                undoRecordCount = 0
            }
        end,
        mutate = function(state, _plan)
            for index = 1, #state.prepared do
                local edit = state.prepared[index]
                if edit.effective then
                    applyPreparedNoteChanges(
                        edit.note,
                        edit.changes,
                        edit.path
                    )
                end
            end
        end,
        verify = function(state, _plan)
            local _project, _track, trackIndex, reference, group, groupIndex =
                resolveGroup(payload)
            local actualContent =
                runtimeState.snapshotNoteContent(group)
            if not runtimeState.noteContentSnapshotsEqual(
                actualContent,
                state.expectedContent
            ) then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not retain the complete requested note edit",
                    {
                        trackIndex = trackIndex,
                        groupIndex = groupIndex,
                        expectedNoteCount = #state.expectedContent,
                        actualNoteCount = #actualContent
                    }
                )
            end

            local wanted = {}
            for index = 1, #state.prepared do
                local edit = state.prepared[index]
                if edit.effective then
                    wanted[edit.expectedAfter] =
                        (wanted[edit.expectedAfter] or 0) + 1
                end
            end
            local notes = json.array()
            local groupUuid = group:getUUID()
            for noteIndex = 1, group:getNumNotes() do
                local note = group:getNote(noteIndex)
                local content =
                    runtimeState.makeNoteContentFingerprint(groupUuid, note)
                if (wanted[content] or 0) > 0 then
                    notes[#notes + 1] =
                        serializeNote(group, reference, note, noteIndex)
                    wanted[content] = wanted[content] - 1
                end
            end
            if #notes ~= state.changedCount then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV retained the Group snapshot but not every edited-note identity",
                    {
                        expectedEditedCount = state.changedCount,
                        actualEditedCount = #notes
                    }
                )
            end
            return {
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = groupUuid,
                editedCount = #notes,
                notes = notes,
                verified = true,
                undoRecordCount = 1
            }
        end
    })
end

function handlers.transform_notes(payload)
    payload = requireObject(payload, "payload")
    local targets = requireArray(payload.notes, "notes", 1, 512)
    local transform = requireObject(payload.transform, "transform")

    local onsetOffsetBlick = optionalInteger(
        transform.onsetOffsetBlick,
        "transform.onsetOffsetBlick",
        -MAX_SAFE_INTEGER,
        MAX_SAFE_INTEGER
    )
    local onsetOffsetSeconds = optionalNumber(
        transform.onsetOffsetSeconds,
        "transform.onsetOffsetSeconds"
    )
    if onsetOffsetBlick ~= nil and onsetOffsetSeconds ~= nil then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "onsetOffsetBlick and onsetOffsetSeconds are mutually exclusive"
        )
    end
    local durationScale = optionalNumber(
        transform.durationScale,
        "transform.durationScale",
        0.000001,
        1000
    ) or 1
    local durationOffsetBlick = optionalInteger(
        transform.durationOffsetBlick,
        "transform.durationOffsetBlick",
        -MAX_SAFE_INTEGER,
        MAX_SAFE_INTEGER,
        0
    )
    local pitchOffsetSemitones = optionalInteger(
        transform.pitchOffsetSemitones,
        "transform.pitchOffsetSemitones",
        -127,
        127,
        0
    )
    if (onsetOffsetBlick or 0) == 0
        and (onsetOffsetSeconds or 0) == 0
        and durationScale == 1
        and durationOffsetBlick == 0
        and pitchOffsetSemitones == 0 then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "At least one non-identity note transform is required"
        )
    end

    local transformSummary = {
        onsetOffsetBlick = onsetOffsetBlick or JSON_NULL,
        onsetOffsetSeconds = onsetOffsetSeconds or JSON_NULL,
        durationScale = durationScale,
        durationOffsetBlick = durationOffsetBlick,
        pitchOffsetSemitones = pitchOffsetSemitones,
        durationUnitPreserved = "blick"
    }

    -- This semantic adapter deterministically expands only caller-supplied
    -- numeric transforms. It never chooses musical intent or target notes.
    return executeCommandPipeline({
        action = "transform_notes",
        requireSerializablePlan = true,
        freshRead = function()
            local project, _track, trackIndex, reference, group, groupIndex =
                resolveGroup(payload)
            return {
                project = project,
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                reference = reference,
                group = group
            }
        end,
        guard = function(state)
            local seen = {}
            local guarded = {}
            for index = 1, #targets do
                local path = "notes[" .. index .. "]"
                local target = requireObject(targets[index], path)
                local noteIndex = requireInteger(
                    target.noteIndex,
                    path .. ".noteIndex",
                    1,
                    state.group:getNumNotes()
                )
                if seen[noteIndex] then
                    raiseBridgeError(
                        "INVALID_ARGUMENT",
                        "The same noteIndex appears more than once",
                        { noteIndex = noteIndex }
                    )
                end
                seen[noteIndex] = true
                local fingerprint = requireString(
                    target.fingerprint,
                    path .. ".fingerprint",
                    false
                )
                guarded[#guarded + 1] = {
                    noteIndex = noteIndex,
                    path = path,
                    note = validateFingerprint(
                        state.group,
                        noteIndex,
                        fingerprint
                    )
                }
            end
            state.guarded = guarded
        end,
        preflight = function(state)
            local timeAxis =
                onsetOffsetSeconds ~= nil
                and state.project:getTimeAxis()
                or nil
            local referenceOffset =
                onsetOffsetSeconds ~= nil
                and requireInteger(
                    state.reference:getTimeOffset(),
                    "reference.timeOffset",
                    -MAX_SAFE_INTEGER,
                    MAX_SAFE_INTEGER
                )
                or 0
            local expectedContent =
                runtimeState.snapshotNoteContent(state.group)
            local prepared = {}
            local expectedAfter = {}
            local unchangedCount = 0

            for index = 1, #state.guarded do
                local guarded = state.guarded[index]
                local note = guarded.note
                local path = guarded.path
                local changes = {}

                if onsetOffsetBlick ~= nil then
                    changes.onset = requireInteger(
                        note:getOnset() + onsetOffsetBlick,
                        path .. ".transformedOnset",
                        0,
                        MAX_SAFE_INTEGER
                    )
                elseif onsetOffsetSeconds ~= nil then
                    local absoluteOnset =
                        note:getOnset() + referenceOffset
                    local readSeconds, currentSecondsOrError =
                        pcall(function()
                            return timeAxis:getSecondsFromBlick(
                                absoluteOnset
                            )
                        end)
                    if not readSeconds then
                        raiseBridgeError(
                            "UNSUPPORTED_HOST_CAPABILITY",
                            "SynthV could not convert the current note onset to seconds",
                            {
                                capability =
                                    "TimeAxis.getSecondsFromBlick",
                                noteIndex = guarded.noteIndex,
                                cause = tostring(currentSecondsOrError)
                            }
                        )
                    end
                    local currentSeconds = requireFiniteNumber(
                        currentSecondsOrError,
                        path .. ".currentOnsetSeconds"
                    )
                    local targetSeconds = requireFiniteNumber(
                        currentSeconds + onsetOffsetSeconds,
                        path .. ".transformedOnsetSeconds",
                        0
                    )
                    local converted, convertedOrError =
                        pcall(function()
                            return timeAxis:getBlickFromSeconds(
                                targetSeconds
                            )
                        end)
                    if not converted then
                        raiseBridgeError(
                            "INVALID_ARGUMENT",
                            "SynthV rejected the transformed note onset in seconds",
                            {
                                noteIndex = guarded.noteIndex,
                                targetSeconds = targetSeconds,
                                cause = tostring(convertedOrError)
                            }
                        )
                    end
                    changes.onset = requireInteger(
                        convertedOrError - referenceOffset,
                        path .. ".transformedOnset",
                        0,
                        MAX_SAFE_INTEGER
                    )
                end

                if durationScale ~= 1 or durationOffsetBlick ~= 0 then
                    changes.duration = requireInteger(
                        math.floor(
                            note:getDuration() * durationScale + 0.5
                        ) + durationOffsetBlick,
                        path .. ".transformedDuration",
                        1,
                        MAX_SAFE_INTEGER
                    )
                end
                if pitchOffsetSemitones ~= 0 then
                    changes.pitch = requireInteger(
                        note:getPitch() + pitchOffsetSemitones,
                        path .. ".transformedPitch",
                        0,
                        127
                    )
                end

                local effective = {}
                if changes.onset ~= nil
                    and changes.onset ~= note:getOnset() then
                    effective.onset = changes.onset
                end
                if changes.duration ~= nil
                    and changes.duration ~= note:getDuration() then
                    effective.duration = changes.duration
                end
                if changes.pitch ~= nil
                    and changes.pitch ~= note:getPitch() then
                    effective.pitch = changes.pitch
                end

                if next(effective) == nil then
                    unchangedCount = unchangedCount + 1
                else
                    local candidate = note:clone()
                    applyPreparedNoteChanges(
                        candidate,
                        effective,
                        path .. ".changes"
                    )
                    local beforeContent =
                        runtimeState.makeNoteContentFingerprint(
                            state.groupUuid,
                            note
                        )
                    local afterContent =
                        runtimeState.makeNoteContentFingerprint(
                            state.groupUuid,
                            candidate
                        )
                    for contentIndex = 1, #expectedContent do
                        if expectedContent[contentIndex]
                            == beforeContent then
                            expectedContent[contentIndex] =
                                afterContent
                            break
                        end
                    end
                    expectedAfter[#expectedAfter + 1] = afterContent
                    prepared[#prepared + 1] = {
                        note = note,
                        changes = effective,
                        path = path .. ".changes"
                    }
                end
            end
            table.sort(expectedContent)
            state.prepared = prepared
            return {
                changedCount = #prepared,
                targetedCount = #targets,
                unchangedCount = unchangedCount,
                transform = transformSummary,
                expectedContent = expectedContent,
                expectedAfter = expectedAfter
            }
        end,
        alreadySatisfied = function(state, plan)
            return {
                trackIndex = state.trackIndex,
                groupIndex = state.groupIndex,
                groupUuid = state.groupUuid,
                semanticAction = "transform_notes",
                changedCount = 0,
                editedCount = 0,
                notes = json.array(),
                targetedCount = plan.targetedCount,
                transformedCount = 0,
                unchangedCount = plan.unchangedCount,
                transform = plan.transform,
                verified = true,
                undoRecordCount = 0
            }
        end,
        mutate = function(state, _plan)
            for index = 1, #state.prepared do
                local prepared = state.prepared[index]
                applyPreparedNoteChanges(
                    prepared.note,
                    prepared.changes,
                    prepared.path
                )
            end
        end,
        verify = function(_state, plan)
            local _project, _track, trackIndex, reference, group, groupIndex =
                resolveGroup(payload)
            local actualContent =
                runtimeState.snapshotNoteContent(group)
            if not runtimeState.noteContentSnapshotsEqual(
                actualContent,
                plan.expectedContent
            ) then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not retain the complete transformed note result",
                    {
                        trackIndex = trackIndex,
                        groupIndex = groupIndex,
                        expectedNoteCount = #plan.expectedContent,
                        actualNoteCount = #actualContent
                    }
                )
            end

            local wanted = {}
            for index = 1, #plan.expectedAfter do
                local content = plan.expectedAfter[index]
                wanted[content] = (wanted[content] or 0) + 1
            end
            local notes = json.array()
            local groupUuid = group:getUUID()
            for noteIndex = 1, group:getNumNotes() do
                local note = group:getNote(noteIndex)
                local content =
                    runtimeState.makeNoteContentFingerprint(
                        groupUuid,
                        note
                    )
                if (wanted[content] or 0) > 0 then
                    notes[#notes + 1] =
                        serializeNote(
                            group,
                            reference,
                            note,
                            noteIndex
                        )
                    wanted[content] = wanted[content] - 1
                end
            end
            if #notes ~= plan.changedCount then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV retained the Group snapshot but not every transformed-note identity",
                    {
                        expectedEditedCount = plan.changedCount,
                        actualEditedCount = #notes
                    }
                )
            end
            return {
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = groupUuid,
                semanticAction = "transform_notes",
                changedCount = plan.changedCount,
                editedCount = #notes,
                notes = notes,
                targetedCount = plan.targetedCount,
                transformedCount = plan.changedCount,
                unchangedCount = plan.unchangedCount,
                transform = plan.transform,
                verified = true,
                undoRecordCount = 1
            }
        end
    })
end

local function makeDeterministicRandom(seed)
    local state = seed % 2147483647
    if state == 0 then state = 1 end
    return function(minimum, maximum)
        state = (state * 48271) % 2147483647
        local span = maximum - minimum + 1
        return minimum + (state % span)
    end
end

function handlers.humanize_notes(payload)
    payload = requireObject(payload, "payload")
    local _project, _track, trackIndex, _reference, group, groupIndex =
        resolveGroup(payload)
    local targets = requireArray(payload.notes, "notes", 1, 512)
    local seed = optionalInteger(payload.seed, "seed", 0, 2147483647, 1)
    local maxOnsetOffset =
        requireInteger(payload.maxOnsetOffset, "maxOnsetOffset", 0)
    local maxDurationOffset =
        requireInteger(payload.maxDurationOffset, "maxDurationOffset", 0)
    local preserveChords = optionalBoolean(payload.preserveChords, "preserveChords")
    if preserveChords == nil then preserveChords = true end
    if maxOnsetOffset == 0 and maxDurationOffset == 0 then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "At least one humanization offset must be greater than zero"
        )
    end

    local randomInteger = makeDeterministicRandom(seed)
    local chordOffsets = {}
    local edits = json.array()
    local seen = {}
    for index = 1, #targets do
        local path = "notes[" .. index .. "]"
        local target = requireObject(targets[index], path)
        local noteIndex = requireInteger(
            target.noteIndex,
            path .. ".noteIndex",
            1,
            group:getNumNotes()
        )
        if seen[noteIndex] then
            raiseBridgeError("INVALID_ARGUMENT", "The same noteIndex appears more than once", {
                noteIndex = noteIndex
            })
        end
        seen[noteIndex] = true
        local fingerprint = requireString(
            target.fingerprint,
            path .. ".fingerprint",
            false
        )
        local note = validateFingerprint(group, noteIndex, fingerprint)
        local onsetOffset
        if preserveChords then
            local chordKey = tostring(note:getOnset())
            onsetOffset = chordOffsets[chordKey]
            if onsetOffset == nil then
                onsetOffset = randomInteger(-maxOnsetOffset, maxOnsetOffset)
                chordOffsets[chordKey] = onsetOffset
            end
        else
            onsetOffset = randomInteger(-maxOnsetOffset, maxOnsetOffset)
        end
        local durationOffset =
            randomInteger(-maxDurationOffset, maxDurationOffset)
        edits[#edits + 1] = {
            noteIndex = noteIndex,
            fingerprint = fingerprint,
            changes = {
                onset = math.max(0, note:getOnset() + onsetOffset),
                duration = math.max(1, note:getDuration() + durationOffset)
            }
        }
    end

    local result = handlers.edit_notes({
        trackIndex = trackIndex,
        groupIndex = groupIndex,
        groupUuid = group:getUUID(),
        edits = edits
    })
    result.semanticAction = "humanize_notes"
    result.seed = seed
    result.maxOnsetOffset = maxOnsetOffset
    result.maxDurationOffset = maxDurationOffset
    result.preserveChords = preserveChords
    return result
end

function handlers.fit_lyrics(payload)
    payload = requireObject(payload, "payload")
    local _project, _track, trackIndex, _reference, group, groupIndex =
        resolveGroup(payload)
    local targets = requireArray(payload.notes, "notes", 1, 512)
    local syllables = requireArray(payload.syllables, "syllables", 1, 512)
    local phonemes = isProvided(payload.phonemes)
        and requireArray(payload.phonemes, "phonemes", 0, 512) or nil
    local fillRemainder =
        optionalString(payload.fillRemainder, "fillRemainder", false) or "reject"
    if fillRemainder ~= "reject" and fillRemainder ~= "keep"
        and fillRemainder ~= "hyphen" then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "fillRemainder must be reject, keep, or hyphen"
        )
    end
    if #syllables > #targets then
        raiseBridgeError("LYRIC_COUNT_MISMATCH", "There are more syllables than target notes", {
            noteCount = #targets,
            syllableCount = #syllables
        })
    end
    if fillRemainder == "reject" and #syllables ~= #targets then
        raiseBridgeError("LYRIC_COUNT_MISMATCH", "Syllable and note counts must match", {
            noteCount = #targets,
            syllableCount = #syllables
        })
    end
    if phonemes and #phonemes ~= 0 and #phonemes ~= #syllables then
        raiseBridgeError(
            "PHONEME_COUNT_MISMATCH",
            "phonemes must be empty or contain one entry per supplied syllable"
        )
    end

    local edits = json.array()
    local seen = {}
    for index = 1, #targets do
        local path = "notes[" .. index .. "]"
        local target = requireObject(targets[index], path)
        local noteIndex = requireInteger(
            target.noteIndex,
            path .. ".noteIndex",
            1,
            group:getNumNotes()
        )
        if seen[noteIndex] then
            raiseBridgeError("INVALID_ARGUMENT", "The same noteIndex appears more than once", {
                noteIndex = noteIndex
            })
        end
        seen[noteIndex] = true
        local fingerprint = requireString(
            target.fingerprint,
            path .. ".fingerprint",
            false
        )
        local changes = {}
        if index <= #syllables then
            changes.lyrics = requireString(
                syllables[index],
                "syllables[" .. index .. "]",
                true
            )
            if phonemes and #phonemes > 0 then
                changes.phonemes = requireString(
                    phonemes[index],
                    "phonemes[" .. index .. "]",
                    true
                )
            end
        elseif fillRemainder == "hyphen" then
            changes.lyrics = "-"
        end
        if next(changes) ~= nil then
            edits[#edits + 1] = {
                noteIndex = noteIndex,
                fingerprint = fingerprint,
                changes = changes
            }
        end
    end
    if #edits == 0 then
        raiseBridgeError("INVALID_ARGUMENT", "No note lyrics would change")
    end
    local result = handlers.edit_notes({
        trackIndex = trackIndex,
        groupIndex = groupIndex,
        groupUuid = group:getUUID(),
        edits = edits
    })
    result.semanticAction = "fit_lyrics"
    result.syllableCount = #syllables
    result.fillRemainder = fillRemainder
    return result
end

function handlers.apply_expression_preset(payload)
    payload = requireObject(payload, "payload")
    local preset = requireString(payload.preset, "preset", false)
    local strength = optionalNumber(payload.strength, "strength", 0, 2) or 1
    if preset == "vibrato" then
        local targets = requireArray(payload.notes, "notes", 1, 512)
        local edits = json.array()
        for index = 1, #targets do
            local target = requireObject(targets[index], "notes[" .. index .. "]")
            edits[#edits + 1] = {
                noteIndex = target.noteIndex,
                fingerprint = target.fingerprint,
                changes = {
                    attributes = { dF0VbrMod = strength }
                }
            }
        end
        local result = handlers.edit_notes({
            trackIndex = payload.trackIndex,
            groupIndex = payload.groupIndex,
            groupUuid = payload.groupUuid,
            edits = edits
        })
        result.semanticAction = "apply_expression_preset"
        result.preset = preset
        result.strength = strength
        return result
    end

    local beginPosition = requireInteger(payload.beginPosition, "beginPosition", 0)
    local endPosition = requireInteger(
        payload.endPosition,
        "endPosition",
        beginPosition + 1
    )
    local expectedFingerprint = requireString(
        payload.expectedAutomationFingerprint,
        "expectedAutomationFingerprint",
        false
    )
    local parameter
    local points = json.array()
    if preset == "scoop" then
        parameter = "pitchDelta"
        points[#points + 1] = {
            position = beginPosition,
            value = -math.min(1200, 150 * strength)
        }
        points[#points + 1] = {
            position = beginPosition + math.floor((endPosition - beginPosition) * 0.2),
            value = 0
        }
    elseif preset == "falloff" then
        parameter = "pitchDelta"
        points[#points + 1] = {
            position = endPosition - math.floor((endPosition - beginPosition) * 0.2),
            value = 0
        }
        points[#points + 1] = {
            position = endPosition,
            value = -math.min(1200, 150 * strength)
        }
    elseif preset == "crescendo" then
        parameter = "loudness"
        local startValue =
            optionalNumber(payload.startValue, "startValue", -48, 12)
                or (-3 * strength)
        local endValue =
            optionalNumber(payload.endValue, "endValue", -48, 12) or 0
        points[#points + 1] = {
            position = beginPosition,
            value = startValue
        }
        points[#points + 1] = {
            position = endPosition,
            value = endValue
        }
    elseif preset == "breathiness" then
        parameter = "breathiness"
        local startValue =
            optionalNumber(payload.startValue, "startValue", -1, 1) or 0
        local endValue =
            optionalNumber(payload.endValue, "endValue", -1, 1)
                or math.min(1, 0.3 * strength)
        points[#points + 1] = {
            position = beginPosition,
            value = startValue
        }
        points[#points + 1] = {
            position = endPosition,
            value = endValue
        }
    else
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "preset must be scoop, falloff, vibrato, crescendo, or breathiness"
        )
    end

    local result = handlers.set_automation_points({
        trackIndex = payload.trackIndex,
        groupIndex = payload.groupIndex,
        groupUuid = payload.groupUuid,
        parameter = parameter,
        expectedFingerprint = expectedFingerprint,
        clearMode = "range",
        rangeBegin = beginPosition,
        rangeEnd = endPosition,
        points = points
    })
    result.semanticAction = "apply_expression_preset"
    result.preset = preset
    result.strength = strength
    return result
end

function handlers.set_note_phoneme_properties(payload)
    payload = requireObject(payload, "payload")
    local mode = responseMode(payload)
    local project, _track, trackIndex, reference, group, groupIndex = resolveGroup(payload)
    local edits = requireArray(payload.edits, "edits", 1, 512)
    local prepared = {}
    local seen = {}
    local _selectionContext, selectedNoteIndices =
        validateCurrentEditorGroupGuard(payload, reference, group)
    local requireSelectedNotes =
        optionalBoolean(payload.requireSelectedNotes, "requireSelectedNotes")

    for index = 1, #edits do
        local path = "edits[" .. index .. "]"
        local edit = requireObject(edits[index], path)
        local noteIndex = requireInteger(
            edit.noteIndex,
            path .. ".noteIndex",
            1,
            group:getNumNotes()
        )
        if seen[noteIndex] then
            raiseBridgeError("INVALID_ARGUMENT", "The same noteIndex appears more than once", {
                noteIndex = noteIndex
            })
        end
        seen[noteIndex] = true
        if requireSelectedNotes == true and not selectedNoteIndices[noteIndex] then
            raiseBridgeError(
                "SELECTION_MISMATCH",
                "A target note is not selected in the current piano-roll group",
                {
                    noteIndex = noteIndex,
                    groupUuid = group:getUUID()
                }
            )
        end
        local note = validateFingerprint(
            group,
            noteIndex,
            requireString(edit.fingerprint, path .. ".fingerprint", false)
        )
        local changesPath = path .. ".changes"
        prepared[#prepared + 1] = {
            note = note,
            changes = preparePhonemePropertyChanges(note, edit.changes, changesPath),
            path = changesPath
        }
    end

    createUndoRecord(project)
    for index = 1, #prepared do
        applyPreparedNoteChanges(prepared[index].note, prepared[index].changes, prepared[index].path)
        verifyPhonemePostconditions(
            prepared[index].note,
            prepared[index].changes,
            prepared[index].path,
            "project_write"
        )
    end

    local notes = json.array()
    for index = 1, #prepared do
        local note = prepared[index].note
        local noteIndex = note:getIndexInParent()
        if mode == "compact" then
            notes[#notes + 1] = {
                noteIndex = noteIndex,
                fingerprint = makeNoteFingerprint(group:getUUID(), noteIndex, note)
            }
        else
            notes[#notes + 1] = serializeNote(group, reference, note, noteIndex)
        end
    end
    return {
        trackIndex = trackIndex,
        groupIndex = groupIndex,
        groupUuid = group:getUUID(),
        editedCount = #notes,
        responseMode = mode,
        notes = notes
    }
end

function handlers.delete_notes(payload)
    payload = requireObject(payload, "payload")
    return executeCommandPipeline({
        action = "delete_notes",
        freshRead = function()
            local project, _track, trackIndex, reference, group, groupIndex =
                resolveGroup(payload)
            local targets = requireArray(payload.notes, "notes", 1, 512)
            local prepared = {}
            local seen = {}
            local deleteIndices = {}

            for index = 1, #targets do
                local path = "notes[" .. index .. "]"
                local target = requireObject(targets[index], path)
                local noteIndex = requireInteger(
                    target.noteIndex,
                    path .. ".noteIndex",
                    1,
                    group:getNumNotes()
                )
                if seen[noteIndex] then
                    raiseBridgeError(
                        "INVALID_ARGUMENT",
                        "The same noteIndex appears more than once",
                        { noteIndex = noteIndex }
                    )
                end
                seen[noteIndex] = true
                deleteIndices[noteIndex] = true
                local fingerprint = requireString(
                    target.fingerprint,
                    path .. ".fingerprint",
                    false
                )
                local note =
                    validateFingerprint(group, noteIndex, fingerprint)
                prepared[#prepared + 1] = {
                    noteIndex = noteIndex,
                    note =
                        serializeNote(
                            group,
                            reference,
                            note,
                            noteIndex
                        )
                }
            end

            local groupUuid = group:getUUID()
            local expectedContent = {}
            for noteIndex = 1, group:getNumNotes() do
                if not deleteIndices[noteIndex] then
                    expectedContent[#expectedContent + 1] =
                        runtimeState.makeNoteContentFingerprint(
                            groupUuid,
                            group:getNote(noteIndex)
                        )
                end
            end
            table.sort(prepared, function(left, right)
                return left.noteIndex > right.noteIndex
            end)
            return {
                project = project,
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = groupUuid,
                group = group,
                prepared = prepared,
                expectedContent = expectedContent
            }
        end,
        preflight = function(state)
            return {
                changedCount = #state.prepared
            }
        end,
        alreadySatisfied = function(state, _plan)
            return {
                trackIndex = state.trackIndex,
                groupIndex = state.groupIndex,
                groupUuid = state.groupUuid,
                deletedCount = 0,
                deletedNotes = json.array(),
                verified = true,
                undoRecordCount = 0
            }
        end,
        mutate = function(state, _plan)
            for index = 1, #state.prepared do
                state.group:removeNote(
                    state.prepared[index].noteIndex
                )
            end
        end,
        verify = function(state, _plan)
            local _project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local actualContent =
                runtimeState.snapshotNoteContentInOrder(group)
            if not runtimeState.noteContentSnapshotsEqual(
                actualContent,
                state.expectedContent
            ) then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not retain the complete requested note deletion",
                    {
                        trackIndex = trackIndex,
                        groupIndex = groupIndex,
                        expectedNoteCount = #state.expectedContent,
                        actualNoteCount = #actualContent
                    }
                )
            end

            local deleted = json.array()
            for index = #state.prepared, 1, -1 do
                deleted[#deleted + 1] = state.prepared[index].note
            end
            return {
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                deletedCount = #deleted,
                deletedNotes = deleted,
                verified = true,
                undoRecordCount = 1
            }
        end
    })
end

function handlers.get_note_retakes(payload)
    payload = requireObject(payload, "payload")
    local _project, _track, trackIndex, _reference, group, groupIndex, note, noteIndex, retakes =
        resolveRetakeNote(payload, false)
    local result = serializeRetakes(group, note, noteIndex, retakes)
    result.trackIndex = trackIndex
    result.groupIndex = groupIndex
    result.groupUuid = group:getUUID()
    return result
end

function handlers.generate_note_retake(payload)
    payload = requireObject(payload, "payload")
    local project, _track, trackIndex, _reference, group, groupIndex, note, noteIndex, retakes =
        resolveRetakeNote(payload, true)
    local newDuration = optionalBoolean(payload.newDuration, "newDuration")
    local newPitch = optionalBoolean(payload.newPitch, "newPitch")
    local newTimbre = optionalBoolean(payload.newTimbre, "newTimbre")
    if newDuration == nil then newDuration = true end
    if newPitch == nil then newPitch = true end
    if newTimbre == nil then newTimbre = true end
    local activate = optionalBoolean(payload.activate, "activate")
    if activate == nil then activate = false end
    if not newDuration and not newPitch and not newTimbre then
        raiseBridgeError("INVALID_ARGUMENT", "At least one retake variation must be enabled")
    end

    createUndoRecord(project)
    local takeId = retakes:generateTake(newDuration, newPitch, newTimbre)
    local tracked = getTrackedRetakeIds(retakes)
    tracked[#tracked + 1] = takeId
    retakes:setScriptData(RETAKE_IDS_KEY, tracked)
    if activate then
        retakes:setActiveTake(takeId)
    end
    local result = serializeRetakes(group, note, noteIndex, retakes)
    result.trackIndex = trackIndex
    result.groupIndex = groupIndex
    result.groupUuid = group:getUUID()
    result.generatedTakeId = takeId
    result.activated = activate
    return result
end

function handlers.activate_note_retake(payload)
    payload = requireObject(payload, "payload")
    local project, _track, trackIndex, _reference, group, groupIndex, note, noteIndex, retakes =
        resolveRetakeNote(payload, true)
    local takeId = requireInteger(payload.takeId, "takeId", 0)
    local tracked = getTrackedRetakeIds(retakes)
    if not hasTrackedRetakeId(tracked, takeId) then
        raiseBridgeError(
            "UNKNOWN_RETAKE_ID",
            "Only the default take or a take ID generated and tracked by this bridge can be activated",
            { takeId = takeId, trackedTakeIds = tracked }
        )
    end
    createUndoRecord(project)
    retakes:setActiveTake(takeId)
    local result = serializeRetakes(group, note, noteIndex, retakes)
    result.trackIndex = trackIndex
    result.groupIndex = groupIndex
    result.groupUuid = group:getUUID()
    result.activatedTakeId = takeId
    return result
end

function handlers.delete_note_retake(payload)
    payload = requireObject(payload, "payload")
    local project, _track, trackIndex, _reference, group, groupIndex, note, noteIndex, retakes =
        resolveRetakeNote(payload, true)
    local takeId = requireInteger(payload.takeId, "takeId", 1)
    local tracked = getTrackedRetakeIds(retakes)
    if not hasTrackedRetakeId(tracked, takeId) then
        raiseBridgeError(
            "UNKNOWN_RETAKE_ID",
            "Only a take ID generated and tracked by this bridge can be deleted",
            { takeId = takeId, trackedTakeIds = tracked }
        )
    end
    local remaining = json.array()
    for index = 1, #tracked do
        if tracked[index] ~= takeId then
            remaining[#remaining + 1] = tracked[index]
        end
    end
    createUndoRecord(project)
    retakes:deleteTake(takeId)
    retakes:setScriptData(RETAKE_IDS_KEY, remaining)
    local result = serializeRetakes(group, note, noteIndex, retakes)
    result.trackIndex = trackIndex
    result.groupIndex = groupIndex
    result.groupUuid = group:getUUID()
    result.deletedTakeId = takeId
    return result
end

function handlers.get_pitch_controls(payload)
    payload = requireObject(payload, "payload")
    local _project, _track, trackIndex, _reference, group, groupIndex = resolveGroup(payload)
    local offset = optionalInteger(payload.offset, "offset", 0, nil, 0)
    local limit = optionalInteger(payload.limit, "limit", 1, 1000, 64)
    local pitchControlCount = safeCall(function()
        return group:getNumPitchControls()
    end, 0)
    local controls = json.array()
    local firstIndex = math.min(pitchControlCount + 1, offset + 1)
    local lastIndex = math.min(pitchControlCount, offset + limit)
    for controlIndex = firstIndex, lastIndex do
        controls[#controls + 1] = serializePitchControl(
            group,
            group:getPitchControl(controlIndex),
            controlIndex
        )
    end
    local returnedPitchControlCount = #controls
    local hasMore = lastIndex < pitchControlCount
    if isProvided(payload.sampleOffsets) then
        local rawOffsets = requireArray(payload.sampleOffsets, "sampleOffsets", 1, 10000)
        local offsets = {}
        for index = 1, #rawOffsets do
            offsets[#offsets + 1] =
                requireInteger(rawOffsets[index], "sampleOffsets[" .. index .. "]")
        end
        for controlIndex = 1, #controls do
            if controls[controlIndex].kind == "curve" then
                local control =
                    group:getPitchControl(controls[controlIndex].pitchControlIndex)
                local samples = json.array()
                for offsetIndex = 1, #offsets do
                    samples[#samples + 1] = {
                        offset = offsets[offsetIndex],
                        value = control:getValueAt(offsets[offsetIndex])
                    }
                end
                controls[controlIndex].samples = samples
            end
        end
    end
    return {
        trackIndex = trackIndex,
        groupIndex = groupIndex,
        groupUuid = group:getUUID(),
        pitchControlCount = pitchControlCount,
        returnedPitchControlOffset = offset,
        returnedPitchControlCount = returnedPitchControlCount,
        hasMore = hasMore,
        page = {
            offset = offset,
            limit = limit,
            returnedCount = returnedPitchControlCount,
            nextOffset = hasMore
                and offset + returnedPitchControlCount
                or JSON_NULL
        },
        pitchControls = controls
    }
end

function handlers.add_pitch_controls(payload)
    payload = requireObject(payload, "payload")
    return executeCommandPipeline({
        action = "add_pitch_controls",
        freshRead = function()
            local project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local inputs =
                requireArray(payload.pitchControls, "pitchControls", 1, 512)
            local candidateOk, candidateOrError = pcall(function()
                return group:clone()
            end)
            if not candidateOk then
                raiseBridgeError(
                    "UNSUPPORTED_HOST_CAPABILITY",
                    "SynthV could not clone the Group for Smart Pitch preflight",
                    {
                        capability = "NoteGroup.clone",
                        cause = tostring(candidateOrError)
                    }
                )
            end
            local candidate = candidateOrError
            local prepared = {}
            for index = 1, #inputs do
                local path = "pitchControls[" .. index .. "]"
                local definition =
                    preparePitchControlInput(inputs[index], path)
                local actualOk, actualOrError = pcall(function()
                    return createPitchControl(definition)
                end)
                local candidateControlOk, candidateControlOrError =
                    pcall(function()
                        return createPitchControl(definition)
                    end)
                if not actualOk or not candidateControlOk then
                    raiseBridgeError(
                        "INVALID_ARGUMENT",
                        "SynthV rejected a pitch-control definition",
                        {
                            index = index,
                            cause = tostring(
                                actualOk
                                    and candidateControlOrError
                                    or actualOrError
                            )
                        }
                    )
                end
                prepared[#prepared + 1] = actualOrError
                candidate:addPitchControl(candidateControlOrError)
            end
            return {
                project = project,
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                group = group,
                prepared = prepared,
                expectedContent =
                    runtimeState.snapshotPitchControlContent(candidate)
            }
        end,
        preflight = function(state)
            return { changedCount = #state.prepared }
        end,
        alreadySatisfied = function(state, _plan)
            return {
                trackIndex = state.trackIndex,
                groupIndex = state.groupIndex,
                groupUuid = state.groupUuid,
                addedCount = 0,
                changedCount = 0,
                pitchControls = json.array(),
                verified = true,
                undoRecordCount = 0
            }
        end,
        mutate = function(state, _plan)
            for index = 1, #state.prepared do
                state.group:addPitchControl(state.prepared[index])
            end
        end,
        verify = function(state, plan)
            local _project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local actualContent =
                runtimeState.snapshotPitchControlContent(group)
            if not runtimeState.noteContentSnapshotsEqual(
                actualContent,
                state.expectedContent
            ) then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not retain the requested Smart Pitch additions",
                    {
                        trackIndex = trackIndex,
                        groupIndex = groupIndex,
                        expectedPitchControlCount = #state.expectedContent,
                        actualPitchControlCount = #actualContent
                    }
                )
            end
            return {
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                addedCount = plan.changedCount,
                changedCount = plan.changedCount,
                pitchControls = serializePitchControls(group),
                verified = true,
                undoRecordCount = 1
            }
        end
    })
end

function handlers.edit_pitch_controls(payload)
    payload = requireObject(payload, "payload")
    return executeCommandPipeline({
        action = "edit_pitch_controls",
        freshRead = function()
            local project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local edits = requireArray(payload.edits, "edits", 1, 512)
            local candidateOk, candidateOrError = pcall(function()
                return group:clone()
            end)
            if not candidateOk then
                raiseBridgeError(
                    "UNSUPPORTED_HOST_CAPABILITY",
                    "SynthV could not clone the Group for Smart Pitch preflight",
                    {
                        capability = "NoteGroup.clone",
                        cause = tostring(candidateOrError)
                    }
                )
            end
            local candidate = candidateOrError
            local prepared = {}
            local seen = {}
            local effectiveCount = 0
            for index = 1, #edits do
                local path = "edits[" .. index .. "]"
                local edit = requireObject(edits[index], path)
                local controlIndex = requireInteger(
                    edit.pitchControlIndex,
                    path .. ".pitchControlIndex",
                    1,
                    group:getNumPitchControls()
                )
                if seen[controlIndex] then
                    raiseBridgeError(
                        "INVALID_ARGUMENT",
                        "The same pitchControlIndex appears more than once",
                        { pitchControlIndex = controlIndex }
                    )
                end
                seen[controlIndex] = true
                local control = group:getPitchControl(controlIndex)
                local before =
                    serializePitchControl(group, control, controlIndex)
                validateExpectedFingerprint(
                    before.fingerprint,
                    requireString(
                        edit.fingerprint,
                        path .. ".fingerprint",
                        false
                    ),
                    "STALE_PITCH_CONTROL",
                    "The pitch control changed after it was read"
                )
                local apply = applyPitchControlChanges(
                    control,
                    edit.changes,
                    before.kind,
                    path .. ".changes"
                )
                local candidateControl =
                    candidate:getPitchControl(controlIndex)
                local candidateApply = applyPitchControlChanges(
                    candidateControl,
                    edit.changes,
                    before.kind,
                    path .. ".changes"
                )
                candidateApply(candidateControl)
                local after = serializePitchControl(
                    candidate,
                    candidateControl,
                    controlIndex
                )
                local effective =
                    runtimeState.pitchControlContentValue(before)
                    ~= runtimeState.pitchControlContentValue(after)
                if effective then
                    effectiveCount = effectiveCount + 1
                end
                prepared[#prepared + 1] = {
                    control = control,
                    apply = apply,
                    effective = effective
                }
            end
            return {
                project = project,
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                group = group,
                prepared = prepared,
                effectiveCount = effectiveCount,
                expectedContent =
                    runtimeState.snapshotPitchControlContent(candidate)
            }
        end,
        preflight = function(state)
            return { changedCount = state.effectiveCount }
        end,
        alreadySatisfied = function(state, _plan)
            return {
                trackIndex = state.trackIndex,
                groupIndex = state.groupIndex,
                groupUuid = state.groupUuid,
                editedCount = 0,
                changedCount = 0,
                pitchControls = serializePitchControls(state.group),
                verified = true,
                undoRecordCount = 0
            }
        end,
        mutate = function(state, _plan)
            for index = 1, #state.prepared do
                local prepared = state.prepared[index]
                if prepared.effective then
                    prepared.apply(prepared.control)
                end
            end
        end,
        verify = function(state, plan)
            local _project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local actualContent =
                runtimeState.snapshotPitchControlContent(group)
            if not runtimeState.noteContentSnapshotsEqual(
                actualContent,
                state.expectedContent
            ) then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not retain the requested Smart Pitch edits",
                    {
                        trackIndex = trackIndex,
                        groupIndex = groupIndex,
                        expectedPitchControlCount = #state.expectedContent,
                        actualPitchControlCount = #actualContent
                    }
                )
            end
            return {
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                editedCount = plan.changedCount,
                changedCount = plan.changedCount,
                pitchControls = serializePitchControls(group),
                verified = true,
                undoRecordCount = 1
            }
        end
    })
end

function handlers.delete_pitch_controls(payload)
    payload = requireObject(payload, "payload")
    return executeCommandPipeline({
        action = "delete_pitch_controls",
        freshRead = function()
            local project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local targets = requireArray(
                payload.pitchControls,
                "pitchControls",
                1,
                512
            )
            local candidateOk, candidateOrError = pcall(function()
                return group:clone()
            end)
            if not candidateOk then
                raiseBridgeError(
                    "UNSUPPORTED_HOST_CAPABILITY",
                    "SynthV could not clone the Group for Smart Pitch preflight",
                    {
                        capability = "NoteGroup.clone",
                        cause = tostring(candidateOrError)
                    }
                )
            end
            local candidate = candidateOrError
            local prepared = {}
            local seen = {}
            for index = 1, #targets do
                local path = "pitchControls[" .. index .. "]"
                local target = requireObject(targets[index], path)
                local controlIndex = requireInteger(
                    target.pitchControlIndex,
                    path .. ".pitchControlIndex",
                    1,
                    group:getNumPitchControls()
                )
                if seen[controlIndex] then
                    raiseBridgeError(
                        "INVALID_ARGUMENT",
                        "The same pitchControlIndex appears more than once",
                        { pitchControlIndex = controlIndex }
                    )
                end
                seen[controlIndex] = true
                local serialized = serializePitchControl(
                    group,
                    group:getPitchControl(controlIndex),
                    controlIndex
                )
                validateExpectedFingerprint(
                    serialized.fingerprint,
                    requireString(
                        target.fingerprint,
                        path .. ".fingerprint",
                        false
                    ),
                    "STALE_PITCH_CONTROL",
                    "The pitch control changed after it was read"
                )
                prepared[#prepared + 1] = {
                    pitchControlIndex = controlIndex,
                    pitchControl = serialized
                }
            end
            table.sort(prepared, function(left, right)
                return left.pitchControlIndex
                    > right.pitchControlIndex
            end)
            for index = 1, #prepared do
                candidate:removePitchControl(
                    prepared[index].pitchControlIndex
                )
            end
            return {
                project = project,
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                group = group,
                prepared = prepared,
                expectedContent =
                    runtimeState.snapshotPitchControlContent(candidate)
            }
        end,
        preflight = function(state)
            return { changedCount = #state.prepared }
        end,
        alreadySatisfied = function(state, _plan)
            return {
                trackIndex = state.trackIndex,
                groupIndex = state.groupIndex,
                groupUuid = state.groupUuid,
                deletedCount = 0,
                changedCount = 0,
                deletedPitchControls = json.array(),
                verified = true,
                undoRecordCount = 0
            }
        end,
        mutate = function(state, _plan)
            for index = 1, #state.prepared do
                state.group:removePitchControl(
                    state.prepared[index].pitchControlIndex
                )
            end
        end,
        verify = function(state, plan)
            local _project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local actualContent =
                runtimeState.snapshotPitchControlContent(group)
            if not runtimeState.noteContentSnapshotsEqual(
                actualContent,
                state.expectedContent
            ) then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not retain the requested Smart Pitch deletions",
                    {
                        trackIndex = trackIndex,
                        groupIndex = groupIndex,
                        expectedPitchControlCount = #state.expectedContent,
                        actualPitchControlCount = #actualContent
                    }
                )
            end
            local deleted = json.array()
            for index = #state.prepared, 1, -1 do
                deleted[#deleted + 1] =
                    state.prepared[index].pitchControl
            end
            return {
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                deletedCount = plan.changedCount,
                changedCount = plan.changedCount,
                deletedPitchControls = deleted,
                verified = true,
                undoRecordCount = 1
            }
        end
    })
end

function handlers.get_automation(payload)
    payload = requireObject(payload, "payload")
    local mode = responseMode(payload)
    local _project, _track, trackIndex, _reference, group, groupIndex = resolveGroup(payload)
    local parameterName = requireString(payload.parameter, "parameter", false)
    local automation, serialized = serializeAutomation(group, parameterName)
    local hasBegin = isProvided(payload.rangeBegin)
    local hasEnd = isProvided(payload.rangeEnd)
    if hasBegin ~= hasEnd then
        raiseBridgeError("INVALID_ARGUMENT", "rangeBegin and rangeEnd must be supplied together")
    end
    if hasBegin then
        local rangeBegin = requireInteger(payload.rangeBegin, "rangeBegin", 0)
        local rangeEnd = requireInteger(payload.rangeEnd, "rangeEnd", rangeBegin)
        local rawPoints = automation:getPoints(rangeBegin, rangeEnd)
        local points = json.array()
        for index = 1, #rawPoints do
            points[#points + 1] = {
                position = rawPoints[index][1],
                value = rawPoints[index][2]
            }
        end
        serialized.totalPointCount = serialized.pointCount
        serialized.pointCount = #points
        serialized.points = points
        serialized.returnedRange = {
            beginPosition = rangeBegin,
            endPosition = rangeEnd
        }
    elseif mode == "compact" then
        serialized.points = nil
    end
    serialized.trackIndex = trackIndex
    serialized.groupIndex = groupIndex
    serialized.groupUuid = group:getUUID()
    return serialized
end

function handlers.sample_automation(payload)
    payload = requireObject(payload, "payload")
    local _project, _track, trackIndex, _reference, group, groupIndex = resolveGroup(payload)
    local parameterName = requireString(payload.parameter, "parameter", false)
    local automation, serialized = serializeAutomation(group, parameterName)
    local positions = requireArray(payload.positions, "positions", 1, 10000)
    local interpolation = optionalString(payload.interpolation, "interpolation", false) or "native"
    if interpolation ~= "native" and interpolation ~= "linear" then
        raiseBridgeError("INVALID_ARGUMENT", "interpolation must be native or linear")
    end
    local samples = json.array()
    for index = 1, #positions do
        local position = requireInteger(positions[index], "positions[" .. index .. "]", 0)
        samples[#samples + 1] = {
            position = position,
            value = interpolation == "linear" and automation:getLinear(position) or automation:get(position)
        }
    end
    return {
        trackIndex = trackIndex,
        groupIndex = groupIndex,
        groupUuid = group:getUUID(),
        parameter = serialized.parameter,
        fingerprint = serialized.fingerprint,
        interpolation = interpolation,
        sampleCount = #samples,
        samples = samples
    }
end

function handlers.simplify_automation(payload)
    payload = requireObject(payload, "payload")
    return executeCommandPipeline({
        action = "simplify_automation",
        freshRead = function()
            local project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local parameterName =
                requireString(payload.parameter, "parameter", false)
            local automation, before =
                serializeAutomation(group, parameterName)
            validateExpectedFingerprint(
                before.fingerprint,
                optionalString(
                    payload.expectedFingerprint,
                    "expectedFingerprint",
                    false
                ),
                "STALE_AUTOMATION",
                "The automation curve changed after it was read"
            )
            local beginPosition =
                requireInteger(payload.beginPosition, "beginPosition", 0)
            local endPosition = requireInteger(
                payload.endPosition,
                "endPosition",
                beginPosition
            )
            local threshold =
                optionalNumber(payload.threshold, "threshold", 0)
            local candidate = automation:clone()
            local valid, validationError = pcall(function()
                if threshold == nil then
                    candidate:simplify(beginPosition, endPosition)
                else
                    candidate:simplify(
                        beginPosition,
                        endPosition,
                        threshold
                    )
                end
            end)
            if not valid then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "SynthV rejected the automation simplification",
                    { cause = tostring(validationError) }
                )
            end
            local expectedPoints =
                runtimeState.serializeAutomationPoints(candidate)
            local changed = not runtimeState.automationPointsEqual(
                before.points,
                expectedPoints
            )
            local removedPointCount =
                before.pointCount - #expectedPoints
            return {
                project = project,
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                group = group,
                automation = automation,
                parameterName = parameterName,
                before = before,
                beginPosition = beginPosition,
                endPosition = endPosition,
                threshold = threshold,
                expectedPoints = expectedPoints,
                removedPointCount = removedPointCount,
                changed = changed
            }
        end,
        preflight = function(state)
            return {
                changedCount = state.changed
                    and math.max(1, state.removedPointCount)
                    or 0
            }
        end,
        alreadySatisfied = function(state, _plan)
            local result = state.before
            result.trackIndex = state.trackIndex
            result.groupIndex = state.groupIndex
            result.groupUuid = state.groupUuid
            result.changed = false
            result.changedCount = 0
            result.removedPointCount = 0
            result.simplifiedRange = {
                beginPosition = state.beginPosition,
                endPosition = state.endPosition
            }
            result.threshold = state.threshold or 0.002
            result.verified = true
            result.undoRecordCount = 0
            return result
        end,
        mutate = function(state, _plan)
            if state.threshold == nil then
                state.automation:simplify(
                    state.beginPosition,
                    state.endPosition
                )
            else
                state.automation:simplify(
                    state.beginPosition,
                    state.endPosition,
                    state.threshold
                )
            end
        end,
        verify = function(state, plan)
            local _project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local _automation, after =
                serializeAutomation(group, state.parameterName)
            if not runtimeState.automationPointsEqual(
                state.expectedPoints,
                after.points
            ) then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not retain the requested Automation simplification",
                    {
                        trackIndex = trackIndex,
                        groupIndex = groupIndex,
                        parameter = state.parameterName,
                        expectedPointCount = #state.expectedPoints,
                        actualPointCount = after.pointCount
                    }
                )
            end
            after.trackIndex = trackIndex
            after.groupIndex = groupIndex
            after.groupUuid = group:getUUID()
            after.changed = true
            after.changedCount = plan.changedCount
            after.removedPointCount = state.removedPointCount
            after.simplifiedRange = {
                beginPosition = state.beginPosition,
                endPosition = state.endPosition
            }
            after.threshold = state.threshold or 0.002
            after.verified = true
            after.undoRecordCount = 1
            return after
        end
    })
end

function handlers.set_automation_points(payload)
    payload = requireObject(payload, "payload")
    return executeCommandPipeline({
        action = "set_automation_points",
        freshRead = function()
            local mode = responseMode(payload)
            local project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local parameterName =
                requireString(payload.parameter, "parameter", false)
            local automation, before =
                serializeAutomation(group, parameterName)
            validateExpectedFingerprint(
                before.fingerprint,
                optionalString(
                    payload.expectedFingerprint,
                    "expectedFingerprint",
                    false
                ),
                "STALE_AUTOMATION",
                "The automation curve changed after it was read"
            )
            local interpolationMethod = HOST_2_3.prepareAutomationInterpolation(
                automation,
                payload.interpolationMethod
            )
            local points = requireArray(
                payload.points,
                "points",
                interpolationMethod and 0 or 1,
                10000
            )
            local clearMode =
                optionalString(payload.clearMode, "clearMode", false)
                    or "none"
            if clearMode ~= "none"
                and clearMode ~= "all"
                and clearMode ~= "range" then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "clearMode must be one of none, all, or range"
                )
            end
            local rangeBegin = nil
            local rangeEnd = nil
            if clearMode == "range" then
                rangeBegin =
                    requireInteger(payload.rangeBegin, "rangeBegin", 0)
                rangeEnd = requireInteger(
                    payload.rangeEnd,
                    "rangeEnd",
                    rangeBegin
                )
            elseif isProvided(payload.rangeBegin)
                or isProvided(payload.rangeEnd) then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "rangeBegin/rangeEnd are only valid when clearMode is range"
                )
            end
            local minimum, maximum =
                requireAutomationDefinitionRange(
                    before.definition,
                    "definition.range",
                    parameterName
                )
            local prepared = {}
            for index = 1, #points do
                local path = "points[" .. index .. "]"
                local point = requireObject(points[index], path)
                prepared[#prepared + 1] = {
                    position = requireInteger(
                        point.position,
                        path .. ".position",
                        0
                    ),
                    value = requireFiniteNumber(
                        point.value,
                        path .. ".value",
                        minimum,
                        maximum
                    )
                }
            end
            local expectedPoints =
                runtimeState.expectedAutomationPoints(
                    before.points,
                    clearMode,
                    rangeBegin,
                    rangeEnd,
                    prepared
                )
            local interpolationChanged = interpolationMethod ~= nil
                and not HOST_2_3.interpolationMatches(
                    before.interpolation,
                    interpolationMethod
                )
            return {
                project = project,
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                group = group,
                automation = automation,
                parameterName = parameterName,
                mode = mode,
                before = before,
                prepared = prepared,
                clearMode = clearMode,
                rangeBegin = rangeBegin,
                rangeEnd = rangeEnd,
                expectedPoints = expectedPoints,
                interpolationMethod = interpolationMethod,
                interpolationChanged = interpolationChanged,
                changed = interpolationChanged
                    or not runtimeState.automationPointsEqual(
                        before.points,
                        expectedPoints
                    )
            }
        end,
        preflight = function(state)
            return { changedCount = state.changed and 1 or 0 }
        end,
        alreadySatisfied = function(state, _plan)
            return {
                trackIndex = state.trackIndex,
                groupIndex = state.groupIndex,
                groupUuid = state.groupUuid,
                parameter = state.before.parameter,
                interpolation = state.before.interpolation,
                fingerprint = state.before.fingerprint,
                pointCount = state.before.pointCount,
                addedOrUpdatedCount = 0,
                changedCount = 0,
                clearMode = state.clearMode,
                responseMode = state.mode,
                verified = true,
                undoRecordCount = 0
            }
        end,
        mutate = function(state, _plan)
            if state.clearMode == "all" then
                state.automation:removeAll()
            elseif state.clearMode == "range" then
                removeAutomationClosedRange(
                    state.automation,
                    state.rangeBegin,
                    state.rangeEnd
                )
            end
            for index = 1, #state.prepared do
                state.automation:add(
                    state.prepared[index].position,
                    state.prepared[index].value
                )
            end
            if state.interpolationChanged then
                state.automation:setInterpolationMethod(
                    state.interpolationMethod
                )
            end
        end,
        verify = function(state, plan)
            local _project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local _automation, serialized =
                serializeAutomation(group, state.parameterName)
            if not runtimeState.automationPointsEqual(
                state.expectedPoints,
                serialized.points
            ) then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not retain the complete requested Automation curve",
                    {
                        trackIndex = trackIndex,
                        groupIndex = groupIndex,
                        parameter = state.parameterName,
                        expectedPointCount = #state.expectedPoints,
                        actualPointCount = serialized.pointCount
                    }
                )
            end
            if state.interpolationMethod ~= nil
                and not HOST_2_3.interpolationMatches(
                    serialized.interpolation,
                    state.interpolationMethod
                ) then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not retain the requested Automation interpolation",
                    {
                        trackIndex = trackIndex,
                        groupIndex = groupIndex,
                        parameter = state.parameterName,
                        requestedValue = state.interpolationMethod,
                        actualValue = valueOrNull(serialized.interpolation)
                    }
                )
            end
            serialized.trackIndex = trackIndex
            serialized.groupIndex = groupIndex
            serialized.groupUuid = group:getUUID()
            serialized.addedOrUpdatedCount = #state.prepared
            serialized.changedCount = plan.changedCount
            serialized.clearMode = state.clearMode
            serialized.responseMode = state.mode
            serialized.verified = true
            serialized.undoRecordCount = 1
            if state.mode == "compact" then
                serialized.points = nil
                serialized.definition = nil
            end
            return serialized
        end
    })
end

function handlers.clear_automation(payload)
    payload = requireObject(payload, "payload")
    return executeCommandPipeline({
        action = "clear_automation",
        freshRead = function()
            local project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local parameterName =
                requireString(payload.parameter, "parameter", false)
            local automation, before =
                serializeAutomation(group, parameterName)
            validateExpectedFingerprint(
                before.fingerprint,
                optionalString(
                    payload.expectedFingerprint,
                    "expectedFingerprint",
                    false
                ),
                "STALE_AUTOMATION",
                "The automation curve changed after it was read"
            )
            local hasBegin = isProvided(payload.rangeBegin)
            local hasEnd = isProvided(payload.rangeEnd)
            if hasBegin ~= hasEnd then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "rangeBegin and rangeEnd must be supplied together"
                )
            end
            local rangeBegin = nil
            local rangeEnd = nil
            if hasBegin then
                rangeBegin =
                    requireInteger(payload.rangeBegin, "rangeBegin", 0)
                rangeEnd = requireInteger(
                    payload.rangeEnd,
                    "rangeEnd",
                    rangeBegin
                )
            end
            local clearMode = rangeBegin and "range" or "all"
            local expectedPoints =
                runtimeState.expectedAutomationPoints(
                    before.points,
                    clearMode,
                    rangeBegin,
                    rangeEnd,
                    {}
                )
            return {
                project = project,
                trackIndex = trackIndex,
                groupIndex = groupIndex,
                groupUuid = group:getUUID(),
                group = group,
                automation = automation,
                parameterName = parameterName,
                before = before,
                rangeBegin = rangeBegin,
                rangeEnd = rangeEnd,
                clearMode = clearMode,
                expectedPoints = expectedPoints,
                clearedPointCount =
                    before.pointCount - #expectedPoints
            }
        end,
        preflight = function(state)
            return { changedCount = state.clearedPointCount }
        end,
        alreadySatisfied = function(state, _plan)
            local result = state.before
            result.trackIndex = state.trackIndex
            result.groupIndex = state.groupIndex
            result.groupUuid = state.groupUuid
            result.clearedPointCount = 0
            result.changedCount = 0
            result.clearedRange = state.rangeBegin
                and {
                    beginPosition = state.rangeBegin,
                    endPosition = state.rangeEnd
                }
                or JSON_NULL
            result.verified = true
            result.undoRecordCount = 0
            return result
        end,
        mutate = function(state, _plan)
            if state.rangeBegin then
                removeAutomationClosedRange(
                    state.automation,
                    state.rangeBegin,
                    state.rangeEnd
                )
            else
                state.automation:removeAll()
            end
        end,
        verify = function(state, plan)
            local _project, _track, trackIndex, _reference, group, groupIndex =
                resolveGroup(payload)
            local _automation, serialized =
                serializeAutomation(group, state.parameterName)
            if not runtimeState.automationPointsEqual(
                state.expectedPoints,
                serialized.points
            ) then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not retain the complete requested Automation clear",
                    {
                        trackIndex = trackIndex,
                        groupIndex = groupIndex,
                        parameter = state.parameterName,
                        expectedPointCount = #state.expectedPoints,
                        actualPointCount = serialized.pointCount
                    }
                )
            end
            serialized.trackIndex = trackIndex
            serialized.groupIndex = groupIndex
            serialized.groupUuid = group:getUUID()
            serialized.clearedPointCount = plan.changedCount
            serialized.changedCount = plan.changedCount
            serialized.clearedRange = state.rangeBegin
                and {
                    beginPosition = state.rangeBegin,
                    endPosition = state.rangeEnd
                }
                or JSON_NULL
            serialized.verified = true
            serialized.undoRecordCount = 1
            return serialized
        end
    })
end

runtimeState.expectedAutomationPoints = function(
    beforePoints,
    clearMode,
    rangeBegin,
    rangeEnd,
    prepared
)
    local values = {}
    for index = 1, #beforePoints do
        local point = beforePoints[index]
        local keep = clearMode ~= "all"
            and not (
                clearMode == "range"
                and point.position >= rangeBegin
                and point.position <= rangeEnd
            )
        if keep then values[point.position] = point.value end
    end
    for index = 1, #prepared do
        values[prepared[index].position] = prepared[index].value
    end
    local positions = {}
    for position, _value in pairs(values) do
        positions[#positions + 1] = position
    end
    table.sort(positions)
    local result = json.array()
    for index = 1, #positions do
        result[#result + 1] = {
            position = positions[index],
            value = values[positions[index]]
        }
    end
    return result
end

runtimeState.serializeAutomationPoints = function(automation)
    local rawPoints = automation:getAllPoints()
    local points = json.array()
    for index = 1, #rawPoints do
        points[#points + 1] = {
            position = rawPoints[index][1],
            value = rawPoints[index][2]
        }
    end
    return points
end

runtimeState.snapshotPitchControlContent = function(group)
    local result = {}
    for controlIndex = 1, group:getNumPitchControls() do
        local serialized = serializePitchControl(
            group,
            group:getPitchControl(controlIndex),
            controlIndex
        )
        result[#result + 1] =
            runtimeState.pitchControlContentValue(serialized)
    end
    table.sort(result)
    return result
end

runtimeState.pitchControlContentValue = function(serialized)
    return json.encode({
        kind = serialized.kind,
        position = serialized.position,
        pitch = serialized.pitch,
        points = serialized.points or JSON_NULL
    })
end

runtimeState.groupVoiceChecksSatisfied = function(
    voice,
    checks,
    expectedVocalModes,
    allowAdditionalVocalModes
)
    local ok = pcall(function()
        verifyGroupVoiceChecks(
            voice,
            checks,
            "HOST_POSTCONDITION_FAILED"
        )
        verifyVocalModeSnapshot(
            voice,
            expectedVocalModes,
            "HOST_POSTCONDITION_FAILED",
            allowAdditionalVocalModes
        )
    end)
    return ok
end

function handlers.apply_group_tuning(payload)
    payload = requireObject(payload, "payload")
    local summary = requireString(payload.summary, "summary", false)
    if #summary > 1000 then
        raiseBridgeError("INVALID_ARGUMENT", "summary must be at most 1000 bytes")
    end

    local function applyPreparedAutomation(target, update)
        if update.clearMode == "all" then
            target:removeAll()
        elseif update.clearMode == "range" then
            removeAutomationClosedRange(
                target,
                update.rangeBegin,
                update.rangeEnd
            )
        end
        for pointIndex = 1, #update.points do
            target:add(
                update.points[pointIndex].position,
                update.points[pointIndex].value
            )
        end
    end

    local function preparePlan(state)
    local trackIndex = state.trackIndex
    local reference = state.reference
    local group = state.group
    local groupIndex = state.groupIndex

    local voicePayload = nil
    local voiceUpdate = nil
    local voiceChecks = nil
    local expectedVocalModes = nil
    local allowAdditionalVocalModes = false
    local voiceEffective = false
    if isProvided(payload.voice) then
        voicePayload = requireObject(payload.voice, "voice")
        validateReferenceFingerprint(
            reference,
            requireString(
                payload.referenceFingerprint,
                "referenceFingerprint",
                false
            ),
            trackIndex,
            groupIndex
        )
        voiceUpdate, voiceChecks, expectedVocalModes, allowAdditionalVocalModes =
            prepareGroupVoiceUpdate(reference, voicePayload)
        local currentVoice = safeCall(function()
            return reference:getVoice()
        end, nil)
        voiceEffective = not runtimeState.groupVoiceChecksSatisfied(
            currentVoice,
            voiceChecks,
            expectedVocalModes,
            allowAdditionalVocalModes
        )
    elseif isProvided(payload.referenceFingerprint) then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "referenceFingerprint is only used when voice changes are included"
        )
    end

    local preparedNotes = {}
    local expectedNoteContent = runtimeState.snapshotNoteContent(group)
    local effectiveNoteCount = 0
    if isProvided(payload.noteEdits) then
        local noteEdits = requireArray(payload.noteEdits, "noteEdits", 1, 512)
        local seenNotes = {}
        for index = 1, #noteEdits do
            local path = "noteEdits[" .. index .. "]"
            local edit = requireObject(noteEdits[index], path)
            local noteIndex = requireInteger(
                edit.noteIndex,
                path .. ".noteIndex",
                1,
                group:getNumNotes()
            )
            if seenNotes[noteIndex] then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "The same noteIndex appears more than once",
                    { noteIndex = noteIndex }
                )
            end
            seenNotes[noteIndex] = true
            local note = validateFingerprint(
                group,
                noteIndex,
                requireString(edit.fingerprint, path .. ".fingerprint", false)
            )
            local noteChanges = nil
            local phonemeChanges = nil
            local validationNote = note
            if isProvided(edit.changes) then
                noteChanges =
                    prepareNoteChanges(note, edit.changes, path .. ".changes")
                validationNote = note:clone()
                applyPreparedNoteChanges(
                    validationNote,
                    noteChanges,
                    path .. ".changes"
                )
            end
            if isProvided(edit.phonemeChanges) then
                phonemeChanges = preparePhonemePropertyChanges(
                    validationNote,
                    edit.phonemeChanges,
                    path .. ".phonemeChanges"
                )
            end
            if noteChanges == nil and phonemeChanges == nil then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    path .. " must change note or phoneme data"
                )
            end
            local beforeContent =
                runtimeState.makeNoteContentFingerprint(
                    group:getUUID(),
                    note
                )
            local expectedNote = note:clone()
            if noteChanges ~= nil then
                applyPreparedNoteChanges(
                    expectedNote,
                    noteChanges,
                    path .. ".changes"
                )
            end
            if phonemeChanges ~= nil then
                applyPreparedNoteChanges(
                    expectedNote,
                    phonemeChanges,
                    path .. ".phonemeChanges"
                )
            end
            local expectedAfter =
                runtimeState.makeNoteContentFingerprint(
                    group:getUUID(),
                    expectedNote
                )
            local effective = beforeContent ~= expectedAfter
            if effective then
                effectiveNoteCount = effectiveNoteCount + 1
                for contentIndex = 1, #expectedNoteContent do
                    if expectedNoteContent[contentIndex]
                        == beforeContent then
                        expectedNoteContent[contentIndex] =
                            expectedAfter
                        break
                    end
                end
            end
            preparedNotes[#preparedNotes + 1] = {
                note = note,
                noteIndex = noteIndex,
                noteChanges = noteChanges,
                notePath = path .. ".changes",
                phonemeChanges = phonemeChanges,
                phonemePath = path .. ".phonemeChanges",
                effective = effective,
                expectedAfter = expectedAfter
            }
        end
    end
    table.sort(expectedNoteContent)

    local preparedAutomations = {}
    local effectiveAutomationCount = 0
    if isProvided(payload.automations) then
        local automations = requireArray(payload.automations, "automations", 1, 32)
        local seenParameters = {}
        for index = 1, #automations do
            local path = "automations[" .. index .. "]"
            local input = requireObject(automations[index], path)
            local parameterName =
                requireString(input.parameter, path .. ".parameter", false)
            if seenParameters[parameterName] then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "The same automation parameter appears more than once",
                    { parameter = parameterName }
                )
            end
            seenParameters[parameterName] = true

            local automation, before = serializeAutomation(group, parameterName)
            validateExpectedFingerprint(
                before.fingerprint,
                requireString(
                    input.expectedFingerprint,
                    path .. ".expectedFingerprint",
                    false
                ),
                "STALE_AUTOMATION",
                "The automation curve changed after it was read"
            )

            local clearMode =
                optionalString(input.clearMode, path .. ".clearMode", false)
                    or "none"
            if clearMode ~= "none"
                and clearMode ~= "all"
                and clearMode ~= "range" then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    path .. ".clearMode must be one of none, all, or range"
                )
            end
            local rangeBegin = nil
            local rangeEnd = nil
            if clearMode == "range" then
                rangeBegin =
                    requireInteger(input.rangeBegin, path .. ".rangeBegin", 0)
                rangeEnd = requireInteger(
                    input.rangeEnd,
                    path .. ".rangeEnd",
                    rangeBegin
                )
            elseif isProvided(input.rangeBegin) or isProvided(input.rangeEnd) then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    path .. ".rangeBegin/rangeEnd require clearMode=range"
                )
            end

            local rawPoints =
                requireArray(input.points, path .. ".points", 0, 10000)
            if #rawPoints == 0 and clearMode == "none" then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    path .. " must add points or clear automation"
                )
            end
            local minimum = nil
            local maximum = nil
            if #rawPoints > 0 then
                minimum, maximum = requireAutomationDefinitionRange(
                    before.definition,
                    path .. ".definition.range",
                    parameterName
                )
            end
            local points = {}
            for pointIndex = 1, #rawPoints do
                local pointPath =
                    path .. ".points[" .. pointIndex .. "]"
                local point = requireObject(rawPoints[pointIndex], pointPath)
                points[#points + 1] = {
                    position =
                        requireInteger(point.position, pointPath .. ".position", 0),
                    value = requireFiniteNumber(
                        point.value,
                        pointPath .. ".value",
                        minimum,
                        maximum
                    )
                }
            end

            local prepared = {
                parameter = parameterName,
                automation = automation,
                clearMode = clearMode,
                rangeBegin = rangeBegin,
                rangeEnd = rangeEnd,
                points = points
            }
            prepared.expectedPoints =
                runtimeState.expectedAutomationPoints(
                    before.points,
                    clearMode,
                    rangeBegin,
                    rangeEnd,
                    points
                )
            prepared.effective = not runtimeState.automationPointsEqual(
                before.points,
                prepared.expectedPoints
            )
            if prepared.effective then
                effectiveAutomationCount =
                    effectiveAutomationCount + 1
            end
            preparedAutomations[#preparedAutomations + 1] = prepared
        end
    end

    local preparedPitchControls = nil
    if isProvided(payload.pitchControls) then
        local pitchInput =
            requireObject(payload.pitchControls, "pitchControls")
        for key, _value in pairs(pitchInput) do
            if key ~= "add" and key ~= "edits" and key ~= "deletes" then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "pitchControls contains an unsupported field",
                    { field = key }
                )
            end
        end

        local candidateOk, candidateGroupOrError = pcall(function()
            return group:clone()
        end)
        if not candidateOk then
            raiseBridgeError(
                "UNSUPPORTED_HOST_CAPABILITY",
                "SynthV could not clone the Group for Smart Pitch preflight",
                {
                    capability = "NoteGroup.clone",
                    cause = tostring(candidateGroupOrError)
                }
            )
        end
        local candidateGroup = candidateGroupOrError
        local beforeContent =
            runtimeState.snapshotPitchControlContent(group)
        local edits = {}
        local deletes = {}
        local adds = {}
        local seen = {}
        local requestedOperationCount = 0
        local operationCount = 0

        if isProvided(pitchInput.edits) then
            local inputs = requireArray(
                pitchInput.edits,
                "pitchControls.edits",
                1,
                512
            )
            for index = 1, #inputs do
                local path = "pitchControls.edits[" .. index .. "]"
                local edit = requireObject(inputs[index], path)
                local controlIndex = requireInteger(
                    edit.pitchControlIndex,
                    path .. ".pitchControlIndex",
                    1,
                    group:getNumPitchControls()
                )
                if seen[controlIndex] then
                    raiseBridgeError(
                        "INVALID_ARGUMENT",
                        "A Smart Pitch control appears in more than one operation",
                        { pitchControlIndex = controlIndex }
                    )
                end
                seen[controlIndex] = true
                local control = group:getPitchControl(controlIndex)
                local serialized =
                    serializePitchControl(group, control, controlIndex)
                validateExpectedFingerprint(
                    serialized.fingerprint,
                    requireString(
                        edit.fingerprint,
                        path .. ".fingerprint",
                        false
                    ),
                    "STALE_PITCH_CONTROL",
                    "The pitch control changed after it was read"
                )
                local apply = applyPitchControlChanges(
                    control,
                    edit.changes,
                    serialized.kind,
                    path .. ".changes"
                )
                local candidateControl =
                    candidateGroup:getPitchControl(controlIndex)
                local candidateApply = applyPitchControlChanges(
                    candidateControl,
                    edit.changes,
                    serialized.kind,
                    path .. ".changes"
                )
                candidateApply(candidateControl)
                requestedOperationCount = requestedOperationCount + 1
                local candidateSerialized = serializePitchControl(
                    candidateGroup,
                    candidateControl,
                    controlIndex
                )
                if runtimeState.pitchControlContentValue(serialized)
                    ~= runtimeState.pitchControlContentValue(
                        candidateSerialized
                    ) then
                    edits[#edits + 1] = {
                        control = control,
                        apply = apply
                    }
                    operationCount = operationCount + 1
                end
            end
        end

        if isProvided(pitchInput.deletes) then
            local inputs = requireArray(
                pitchInput.deletes,
                "pitchControls.deletes",
                1,
                512
            )
            for index = 1, #inputs do
                local path =
                    "pitchControls.deletes[" .. index .. "]"
                local target = requireObject(inputs[index], path)
                local controlIndex = requireInteger(
                    target.pitchControlIndex,
                    path .. ".pitchControlIndex",
                    1,
                    group:getNumPitchControls()
                )
                if seen[controlIndex] then
                    raiseBridgeError(
                        "INVALID_ARGUMENT",
                        "A Smart Pitch control appears in more than one operation",
                        { pitchControlIndex = controlIndex }
                    )
                end
                seen[controlIndex] = true
                local serialized = serializePitchControl(
                    group,
                    group:getPitchControl(controlIndex),
                    controlIndex
                )
                validateExpectedFingerprint(
                    serialized.fingerprint,
                    requireString(
                        target.fingerprint,
                        path .. ".fingerprint",
                        false
                    ),
                    "STALE_PITCH_CONTROL",
                    "The pitch control changed after it was read"
                )
                deletes[#deletes + 1] = {
                    pitchControlIndex = controlIndex
                }
                requestedOperationCount = requestedOperationCount + 1
                operationCount = operationCount + 1
            end
            table.sort(deletes, function(left, right)
                return left.pitchControlIndex
                    > right.pitchControlIndex
            end)
            for index = 1, #deletes do
                candidateGroup:removePitchControl(
                    deletes[index].pitchControlIndex
                )
            end
        end

        if isProvided(pitchInput.add) then
            local inputs = requireArray(
                pitchInput.add,
                "pitchControls.add",
                1,
                512
            )
            for index = 1, #inputs do
                local path = "pitchControls.add[" .. index .. "]"
                local definition =
                    preparePitchControlInput(inputs[index], path)
                local actualOk, actualOrError = pcall(function()
                    return createPitchControl(definition)
                end)
                local candidateControlOk, candidateControlOrError =
                    pcall(function()
                        return createPitchControl(definition)
                    end)
                if not actualOk or not candidateControlOk then
                    raiseBridgeError(
                        "INVALID_ARGUMENT",
                        "SynthV rejected a Smart Pitch definition",
                        {
                            index = index,
                            cause = tostring(
                                actualOk
                                    and candidateControlOrError
                                    or actualOrError
                            )
                        }
                    )
                end
                adds[#adds + 1] = actualOrError
                candidateGroup:addPitchControl(
                    candidateControlOrError
                )
                requestedOperationCount = requestedOperationCount + 1
                operationCount = operationCount + 1
            end
        end

        if requestedOperationCount == 0 then
            raiseBridgeError(
                "INVALID_ARGUMENT",
                "pitchControls must add, edit, or delete at least one control"
            )
        end
        local expectedContent =
            runtimeState.snapshotPitchControlContent(candidateGroup)
        preparedPitchControls = {
            edits = edits,
            deletes = deletes,
            adds = adds,
            operationCount = operationCount,
            expectedContent = expectedContent,
            effective = not runtimeState.noteContentSnapshotsEqual(
                beforeContent,
                expectedContent
            )
        }
    end

    if voiceUpdate == nil
        and #preparedNotes == 0
        and #preparedAutomations == 0
        and preparedPitchControls == nil then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "At least one voice, note, phoneme, automation, or Smart Pitch change is required"
        )
    end

    local pitchControlChangedCount =
        preparedPitchControls ~= nil
        and preparedPitchControls.effective
        and preparedPitchControls.operationCount
        or 0
    local changedCount =
        (voiceEffective and 1 or 0)
        + effectiveNoteCount
        + effectiveAutomationCount
        + pitchControlChangedCount

    local automationExpectations = {}
    for index = 1, #preparedAutomations do
        local prepared = preparedAutomations[index]
        automationExpectations[#automationExpectations + 1] = {
            parameter = prepared.parameter,
            clearMode = prepared.clearMode,
            rangeBegin = prepared.rangeBegin,
            rangeEnd = prepared.rangeEnd,
            points = prepared.points,
            expectedPoints = prepared.expectedPoints
        }
    end
    state.voiceUpdate = voiceUpdate
    state.preparedNotes = preparedNotes
    state.preparedAutomations = preparedAutomations
    state.preparedPitchControls = preparedPitchControls

    return {
        summary = summary,
        voiceIncluded = voiceUpdate ~= nil,
        voiceChecks = voiceChecks,
        expectedVocalModes = expectedVocalModes,
        allowAdditionalVocalModes = allowAdditionalVocalModes,
        voiceEffective = voiceEffective,
        expectedNoteContent = expectedNoteContent,
        effectiveNoteCount = effectiveNoteCount,
        automationExpectations = automationExpectations,
        effectiveAutomationCount = effectiveAutomationCount,
        pitchExpectedContent =
            preparedPitchControls ~= nil
            and preparedPitchControls.expectedContent
            or JSON_NULL,
        pitchControlChangedCount = pitchControlChangedCount,
        changedCount = changedCount
    }
    end

    return executeCommandPipeline({
        action = "apply_group_tuning",
        requireSerializablePlan = true,
        freshRead = function()
            local currentProject, _currentTrack, currentTrackIndex,
                currentReference, currentGroup, currentGroupIndex =
                resolveGroup(payload)
            return {
                project = currentProject,
                trackIndex = currentTrackIndex,
                groupIndex = currentGroupIndex,
                groupUuid = currentGroup:getUUID(),
                reference = currentReference,
                group = currentGroup
            }
        end,
        guard = function(state)
            validateCurrentEditorGroupGuard(
                payload,
                state.reference,
                state.group
            )
        end,
        preflight = function(state)
            return preparePlan(state)
        end,
        alreadySatisfied = function(state, plan)
            return {
                trackIndex = state.trackIndex,
                groupIndex = state.groupIndex,
                groupUuid = state.groupUuid,
                summary = plan.summary,
                changedCount = 0,
                voiceChanged = false,
                noteEditedCount = 0,
                automationChangedCount = 0,
                pitchControlChangedCount = 0,
                undoRecordCount = 0,
                verified = true
            }
        end,
        mutate = function(state, plan)
            if plan.voiceEffective then
                local applied, applyError = pcall(function()
                    state.reference:setVoice(state.voiceUpdate)
                end)
                if not applied then
                    raiseBridgeError(
                        "HOST_WRITE_FAILED",
                        "SynthV rejected a prevalidated group voice update",
                        { cause = tostring(applyError) }
                    )
                end
            end

            for index = 1, #state.preparedNotes do
                local prepared = state.preparedNotes[index]
                if prepared.effective then
                    if prepared.noteChanges ~= nil then
                        applyPreparedNoteChanges(
                            prepared.note,
                            prepared.noteChanges,
                            prepared.notePath
                        )
                    end
                    if prepared.phonemeChanges ~= nil then
                        applyPreparedNoteChanges(
                            prepared.note,
                            prepared.phonemeChanges,
                            prepared.phonemePath
                        )
                    end
                end
            end

            for index = 1, #state.preparedAutomations do
                local prepared = state.preparedAutomations[index]
                if prepared.effective then
                    applyPreparedAutomation(
                        prepared.automation,
                        prepared
                    )
                end
            end

            if state.preparedPitchControls ~= nil
                and state.preparedPitchControls.effective then
                for index = 1, #state.preparedPitchControls.edits do
                    local prepared =
                        state.preparedPitchControls.edits[index]
                    prepared.apply(prepared.control)
                end
                for index = 1, #state.preparedPitchControls.deletes do
                    state.group:removePitchControl(
                        state.preparedPitchControls.deletes[index]
                            .pitchControlIndex
                    )
                end
                for index = 1, #state.preparedPitchControls.adds do
                    state.group:addPitchControl(
                        state.preparedPitchControls.adds[index]
                    )
                end
            end
        end,
        verify = function(_state, plan)
            local _currentProject, _currentTrack, currentTrackIndex,
                currentReference, currentGroup, currentGroupIndex =
                resolveGroup(payload)

            if plan.voiceIncluded then
                local updatedVoice = safeCall(function()
                    return currentReference:getVoice()
                end, nil)
                verifyGroupVoiceChecks(
                    updatedVoice,
                    plan.voiceChecks,
                    "HOST_POSTCONDITION_FAILED"
                )
                verifyVocalModeSnapshot(
                    updatedVoice,
                    plan.expectedVocalModes,
                    "HOST_POSTCONDITION_FAILED",
                    plan.allowAdditionalVocalModes
                )
            end

            local actualNoteContent =
                runtimeState.snapshotNoteContent(currentGroup)
            if not runtimeState.noteContentSnapshotsEqual(
                actualNoteContent,
                plan.expectedNoteContent
            ) then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not retain the complete aggregate note result",
                    {
                        expectedNoteCount = #plan.expectedNoteContent,
                        actualNoteCount = #actualNoteContent
                    }
                )
            end

            for index = 1, #plan.automationExpectations do
                local prepared = plan.automationExpectations[index]
                local currentAutomation, serialized =
                    serializeAutomation(
                        currentGroup,
                        prepared.parameter
                    )
                verifyPreparedAutomation(
                    currentAutomation,
                    prepared.clearMode,
                    prepared.rangeBegin,
                    prepared.rangeEnd,
                    prepared.points
                )
                if not runtimeState.automationPointsEqual(
                    prepared.expectedPoints,
                    serialized.points
                ) then
                    raiseBridgeError(
                        "HOST_POSTCONDITION_FAILED",
                        "SynthV changed Automation outside the requested aggregate effect",
                        {
                            parameter = prepared.parameter,
                            expectedPointCount =
                                #prepared.expectedPoints,
                            actualPointCount =
                                #serialized.points
                        }
                    )
                end
            end

            if plan.pitchExpectedContent ~= JSON_NULL then
                local actualPitchContent =
                    runtimeState.snapshotPitchControlContent(
                        currentGroup
                    )
                if not runtimeState.noteContentSnapshotsEqual(
                    actualPitchContent,
                    plan.pitchExpectedContent
                ) then
                    raiseBridgeError(
                        "HOST_POSTCONDITION_FAILED",
                        "SynthV did not retain the complete Smart Pitch aggregate result",
                        {
                            expectedPitchControlCount =
                                #plan.pitchExpectedContent,
                            actualPitchControlCount =
                                #actualPitchContent
                        }
                    )
                end
            end

            return {
                trackIndex = currentTrackIndex,
                groupIndex = currentGroupIndex,
                groupUuid = currentGroup:getUUID(),
                summary = plan.summary,
                changedCount = plan.changedCount,
                voiceChanged = plan.voiceEffective,
                noteEditedCount = plan.effectiveNoteCount,
                automationChangedCount =
                    plan.effectiveAutomationCount,
                pitchControlChangedCount =
                    plan.pitchControlChangedCount,
                undoRecordCount = 1,
                verified = true
            }
        end
    })
end

function handlers.get_editor_view(payload)
    payload = requireObject(payload, "payload")
    local viewName = optionalString(payload.view, "view", false) or "mainEditor"
    return serializeNavigation(viewName, getNavigation(viewName))
end

function handlers.set_editor_view(payload)
    payload = requireObject(payload, "payload")
    local viewName = optionalString(payload.view, "view", false) or "mainEditor"
    local navigation = getNavigation(viewName)
    local timeLeft = optionalNumber(payload.timeLeft, "timeLeft")
    local timeRight = optionalNumber(payload.timeRight, "timeRight")
    local timeScale = optionalNumber(payload.timeScale, "timeScale", 0.000000000001)
    local valueCenter = optionalNumber(payload.valueCenter, "valueCenter")
    if timeLeft == nil and timeRight == nil and timeScale == nil and valueCenter == nil then
        raiseBridgeError("INVALID_ARGUMENT", "At least one viewport field must be supplied")
    end
    if timeLeft ~= nil and timeRight ~= nil and timeRight <= timeLeft then
        raiseBridgeError("INVALID_ARGUMENT", "timeRight must be greater than timeLeft")
    end
    if timeLeft ~= nil then navigation:setTimeLeft(timeLeft) end
    if timeRight ~= nil then navigation:setTimeRight(timeRight) end
    if timeScale ~= nil then navigation:setTimeScale(timeScale) end
    if valueCenter ~= nil then navigation:setValueCenter(valueCenter) end
    local result = serializeNavigation(viewName, navigation)
    result.applied = {
        timeLeft = timeLeft or JSON_NULL,
        timeRight = timeRight or JSON_NULL,
        timeScale = timeScale or JSON_NULL,
        valueCenter = valueCenter or JSON_NULL
    }
    return result
end

function handlers.snap_position(payload)
    payload = requireObject(payload, "payload")
    local viewName = optionalString(payload.view, "view", false) or "mainEditor"
    local position = requireFiniteNumber(payload.position, "position")
    local navigation = getNavigation(viewName)
    return {
        view = viewName,
        position = position,
        snappedPosition = navigation:snap(position)
    }
end

function handlers.convert_editor_coordinates(payload)
    payload = requireObject(payload, "payload")
    local viewName = optionalString(payload.view, "view", false) or "mainEditor"
    local navigation = getNavigation(viewName)
    local result = { view = viewName }
    local supplied = 0
    if isProvided(payload.time) then
        local time = requireFiniteNumber(payload.time, "time")
        result.time = time
        result.x = navigation:t2x(time)
        supplied = supplied + 1
    end
    if isProvided(payload.x) then
        local x = requireFiniteNumber(payload.x, "x")
        result.xInput = x
        result.timeFromX = navigation:x2t(x)
        supplied = supplied + 1
    end
    if isProvided(payload.value) then
        local value = requireFiniteNumber(payload.value, "value")
        result.value = value
        result.y = navigation:v2y(value)
        supplied = supplied + 1
    end
    if isProvided(payload.y) then
        local y = requireFiniteNumber(payload.y, "y")
        result.yInput = y
        result.valueFromY = navigation:y2v(y)
        supplied = supplied + 1
    end
    if supplied == 0 then
        raiseBridgeError("INVALID_ARGUMENT", "Supply at least one of time, x, value, or y")
    end
    return result
end

function handlers.script_data(payload)
    payload = requireObject(payload, "payload")
    local operation = requireString(payload.operation, "operation", false)
    local project, object, locator = resolveScriptDataObject(payload)
    local result = {
        operation = operation,
        objectType = payload.objectType,
        locator = locator
    }
    if operation == "list" then
        local keys = object:getScriptDataKeys()
        local bridgeKeys = json.array()
        for index = 1, #keys do
            if keys[index]:sub(1, #SCRIPT_DATA_PREFIX) == SCRIPT_DATA_PREFIX then
                bridgeKeys[#bridgeKeys + 1] = keys[index]
            end
        end
        result.keys = bridgeKeys
        return result
    end

    local key = requireString(payload.key, "key", false)
    if key:sub(1, #SCRIPT_DATA_PREFIX) ~= SCRIPT_DATA_PREFIX then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "Script-data keys must begin with " .. SCRIPT_DATA_PREFIX
        )
    end
    if operation == "get" then
        result.exists = object:hasScriptData(key)
        result.value = sanitizeForJson(object:getScriptData(key))
        return result
    elseif operation == "set" then
        if not isProvided(payload.value) then
            raiseBridgeError("INVALID_ARGUMENT", "value is required for operation=set")
        end
        local expectedEncoded = nil
        local encodable, encodeError = pcall(function()
            expectedEncoded = json.encode(payload.value)
        end)
        if not encodable then
            raiseBridgeError("INVALID_ARGUMENT", "value must be JSON-serializable", {
                cause = tostring(encodeError)
            })
        end
        if object:hasScriptData(key) then
            local currentEncoded = nil
            local currentEncodable = pcall(function()
                currentEncoded = json.encode(object:getScriptData(key))
            end)
            if currentEncodable and currentEncoded == expectedEncoded then
                result.exists = true
                result.value = sanitizeForJson(object:getScriptData(key))
                result.changedCount = 0
                result.alreadySatisfied = true
                result.undoRecordCount = 0
                result.verified = true
                return result
            end
        end
        createUndoRecord(project)
        object:setScriptData(key, payload.value)
        local observedExists = object:hasScriptData(key)
        local observedValue = object:getScriptData(key)
        local observedEncoded = nil
        local observedEncodable = pcall(function()
            observedEncoded = json.encode(observedValue)
        end)
        if not observedExists or not observedEncodable or observedEncoded ~= expectedEncoded then
            raiseUndoRequiredPostconditionError(
                "script_data",
                "SynthV did not retain the requested script-data value",
                { key = key }
            )
        end
        result.exists = observedExists
        result.value = sanitizeForJson(observedValue)
        result.changedCount = 1
        result.undoRecordCount = 1
        result.verified = true
        return result
    elseif operation == "remove" then
        local existed = object:hasScriptData(key)
        if not existed then
            result.removed = false
            result.changedCount = 0
            result.alreadySatisfied = true
            result.undoRecordCount = 0
            result.verified = true
            return result
        end
        createUndoRecord(project)
        object:removeScriptData(key)
        if object:hasScriptData(key) then
            raiseUndoRequiredPostconditionError(
                "script_data",
                "SynthV did not remove the requested script-data value",
                { key = key }
            )
        end
        result.removed = true
        result.changedCount = 1
        result.undoRecordCount = 1
        result.verified = true
        return result
    end
    raiseBridgeError("INVALID_ARGUMENT", "operation must be list, get, set, or remove")
end

function handlers.get_track_mixer(payload)
    payload = requireObject(payload, "payload")
    local _project, track, trackIndex = resolveTrack(payload)
    local result = serializeMixer(track)
    -- TrackMixer:getFxParams() exists from SynthV 2.3.0 but is undocumented;
    -- writes stay unexposed until the host documents parameter ranges.
    local fx = safeCall(function()
        local mixer = track:getMixer()
        if mixer.getFxParams == nil then
            return nil
        end
        return mixer:getFxParams()
    end, nil)
    if type(fx) == "table" then
        result.fx = sanitizeForJson(fx)
    end
    result.trackIndex = trackIndex
    result.trackFingerprint = makeTrackFingerprint(track)
    result.trackName = track:getName()
    return result
end

function handlers.set_track_mixer(payload)
    payload = requireObject(payload, "payload")
    return executeCommandPipeline({
        action = "set_track_mixer",
        freshRead = function()
            local project, track, trackIndex = resolveTrack(payload)
            return {
                project = project,
                track = track,
                trackIndex = trackIndex
            }
        end,
        guard = function(state)
            validateTrackFingerprint(
                state.track,
                optionalString(
                    payload.trackFingerprint,
                    "trackFingerprint",
                    false
                ),
                state.trackIndex
            )
        end,
        preflight = function(state)
            local plan = {
                gain = optionalNumber(
                    payload.gainDecibel,
                    "gainDecibel",
                    -24,
                    24
                ),
                pan = optionalNumber(payload.pan, "pan", -1, 1),
                muted = optionalBoolean(payload.muted, "muted"),
                solo = optionalBoolean(payload.solo, "solo"),
                before = serializeMixer(state.track),
                changedCount = 0
            }
            if plan.gain == nil and plan.pan == nil
                and plan.muted == nil and plan.solo == nil then
                raiseBridgeError(
                    "INVALID_ARGUMENT",
                    "At least one mixer field must be supplied"
                )
            end
            if plan.gain ~= nil
                and not numbersMatch(
                    plan.before.gainDecibel,
                    plan.gain
                ) then
                plan.changedCount = plan.changedCount + 1
            end
            if plan.pan ~= nil
                and not numbersMatch(plan.before.pan, plan.pan) then
                plan.changedCount = plan.changedCount + 1
            end
            if plan.muted ~= nil and plan.before.muted ~= plan.muted then
                plan.changedCount = plan.changedCount + 1
            end
            if plan.solo ~= nil and plan.before.solo ~= plan.solo then
                plan.changedCount = plan.changedCount + 1
            end
            return plan
        end,
        alreadySatisfied = function(state, plan)
            local result = plan.before
            result.trackIndex = state.trackIndex
            result.trackName = state.track:getName()
            result.changedCount = 0
            result.alreadySatisfied = true
            result.undoRecordCount = 0
            result.verified = true
            return result
        end,
        mutate = function(state, plan)
            local mixer = state.track:getMixer()
            if plan.gain ~= nil then
                mixer:setGainDecibel(plan.gain)
            end
            if plan.pan ~= nil then
                mixer:setPan(plan.pan)
            end
            if plan.muted ~= nil then
                mixer:setMuted(plan.muted)
            end
            if plan.solo ~= nil then
                mixer:setSolo(plan.solo)
            end
        end,
        verify = function(state, plan)
            local result = serializeMixer(state.track)
            local verificationError = nil
            if plan.gain ~= nil
                and not numbersMatch(result.gainDecibel, plan.gain) then
                verificationError = "gainDecibel"
            elseif plan.pan ~= nil
                and not numbersMatch(result.pan, plan.pan) then
                verificationError = "pan"
            elseif plan.muted ~= nil and result.muted ~= plan.muted then
                verificationError = "muted"
            elseif plan.solo ~= nil and result.solo ~= plan.solo then
                verificationError = "solo"
            end
            if verificationError ~= nil then
                raiseBridgeError(
                    "HOST_POSTCONDITION_FAILED",
                    "SynthV did not retain the requested mixer state",
                    { field = verificationError }
                )
            end
            result.trackIndex = state.trackIndex
            result.trackName = state.track:getName()
            result.changedCount = plan.changedCount
            result.undoRecordCount = 1
            result.verified = true
            return result
        end
    })
end

function handlers.playback(payload)
    payload = requireObject(payload, "payload")
    local operation = requireString(payload.operation, "operation", false)
    local playback = SV:getPlayback()

    if operation == "play" then
        playback:play()
    elseif operation == "pause" then
        playback:pause()
    elseif operation == "stop" then
        playback:stop()
    elseif operation == "seek" then
        playback:seek(requireFiniteNumber(payload.timeSeconds, "timeSeconds", 0))
    elseif operation == "loop" then
        local beginSeconds = requireFiniteNumber(payload.timeSeconds, "timeSeconds", 0)
        local endSeconds = requireFiniteNumber(payload.endSeconds, "endSeconds", 0)
        if endSeconds <= beginSeconds then
            raiseBridgeError("INVALID_ARGUMENT", "endSeconds must be greater than timeSeconds")
        end
        playback:loop(beginSeconds, endSeconds)
    elseif operation ~= "status" then
        raiseBridgeError("INVALID_ARGUMENT", "Unsupported playback operation", { operation = operation })
    end

    return {
        operation = operation,
        status = playback:getStatus(),
        playheadSeconds = playback:getPlayhead()
    }
end

local function invokeActionHandler(action, payload)
    validateSharedGroupWriteSafety(action, payload)
    return handlers[action](payload)
end

local function transactionScopeKey(action, payload)
    if action == "set_time_axis" then
        return "time-axis"
    end
    if action == "create_note_group" or action == "add_track"
        or action == "clone_track" or action == "clone_track_shell"
        or action == "create_harmony_track" then
        return nil
    end
    local groupContentWrite = GROUP_CONTENT_WRITE_ACTIONS[action]
        or (action == "update_group" and isProvided(payload.name))
        or (action == "script_data"
            and (payload.operation == "set" or payload.operation == "remove")
            and (payload.objectType == "group"
                or payload.objectType == "note"
                or payload.objectType == "retakes"
                or payload.objectType == "automation"
                or payload.objectType == "pitchControl"))
    if groupContentWrite then
        if isProvided(payload.groupUuid) then
            return "group-content:" .. tostring(payload.groupUuid)
        end
        if isProvided(payload.trackIndex) then
            return table.concat({
                "group-location",
                tostring(payload.trackIndex),
                tostring(payload.groupIndex or 1)
            }, ":")
        end
    end
    if (action == "update_group" or action == "set_group_voice"
            or action == "delete_group_reference")
        and isProvided(payload.trackIndex) then
        return table.concat({
            "group-reference",
            tostring(payload.trackIndex),
            tostring(payload.groupIndex or 1)
        }, ":")
    end
    if isProvided(payload.trackIndex) then
        return "track:" .. tostring(payload.trackIndex)
    end
    if isProvided(payload.targetTrackIndex) then
        return "track:" .. tostring(payload.targetTrackIndex)
    end
    if isProvided(payload.sourceTrackIndex) and action ~= "clone_group_reference" then
        return "track:" .. tostring(payload.sourceTrackIndex)
    end
    if isProvided(payload.groupUuid) then
        return "library-group:" .. tostring(payload.groupUuid)
    end
    if isProvided(payload.libraryIndex) then
        return "library-group-index:" .. tostring(payload.libraryIndex)
    end
    return action
end

local function inspectForwardResultReferences(value, currentStepIndex, path)
    if value == JSON_NULL or type(value) ~= "table" then
        return 0
    end
    if isObject(value) and isProvided(value["$result"]) then
        local keyCount = 0
        for _key, _nested in pairs(value) do keyCount = keyCount + 1 end
        if keyCount ~= 1 then
            raiseBridgeError(
                "INVALID_TRANSACTION_REFERENCE",
                "$result must be the only field in a result-reference object",
                { stepIndex = currentStepIndex, path = path }
            )
        end
        local reference = requireObject(value["$result"], path .. ".$result")
        if currentStepIndex <= 1 then
            raiseBridgeError(
                "INVALID_TRANSACTION_REFERENCE",
                "The first transaction step cannot reference a prior result",
                { stepIndex = currentStepIndex, path = path }
            )
        end
        if type(reference.step) ~= "number"
            or reference.step % 1 ~= 0
            or reference.step < 1
            or reference.step >= currentStepIndex then
            raiseBridgeError(
                "INVALID_TRANSACTION_REFERENCE",
                "A forward result reference must point to an earlier transaction step",
                {
                    stepIndex = currentStepIndex,
                    referencedStep = reference.step or JSON_NULL,
                    path = path
                }
            )
        end
        local segments = requireArray(
            reference.path,
            path .. ".$result.path",
            0,
            16
        )
        for segmentIndex = 1, #segments do
            local segment = segments[segmentIndex]
            if type(segment) ~= "string"
                and (type(segment) ~= "number" or segment % 1 ~= 0) then
                raiseBridgeError(
                    "INVALID_TRANSACTION_REFERENCE",
                    "A result-reference path segment must be a string or integer",
                    {
                        stepIndex = currentStepIndex,
                        path = path,
                        pathIndex = segmentIndex
                    }
                )
            end
        end
        return 1
    end
    local count = 0
    if isSequentialArray(value) then
        for index = 1, #value do
            count = count + inspectForwardResultReferences(
                value[index],
                currentStepIndex,
                path .. "[" .. index .. "]"
            )
        end
        return count
    end
    for key, nested in pairs(value) do
        count = count + inspectForwardResultReferences(
            nested,
            currentStepIndex,
            path .. "." .. tostring(key)
        )
    end
    return count
end

local function validateTransactionSteps(value, path, inspectDependencies)
    local rawSteps = requireArray(value, path, 1, 32)
    local steps = {}
    for index = 1, #rawSteps do
        local stepPath = path .. "[" .. index .. "]"
        local rawStep = requireObject(rawSteps[index], stepPath)
        local action = requireString(rawStep.action, stepPath .. ".action", false)
        if action == "apply_transaction" or action == "rollback_transaction"
            or not PROJECT_WRITE_ACTIONS[action] or not handlers[action] then
            raiseBridgeError(
                "INVALID_TRANSACTION_ACTION",
                "A transaction step must be a supported non-transaction project write",
                { stepIndex = index, action = action }
            )
        end
        local stepPayload =
            requireObject(rawStep.payload, stepPath .. ".payload")
        local dependencyCount = 0
        if inspectDependencies then
            dependencyCount = inspectForwardResultReferences(
                stepPayload,
                index,
                stepPath .. ".payload"
            )
        end
        steps[#steps + 1] = {
            action = action,
            payload = stepPayload,
            dependencyCount = dependencyCount
        }
    end
    return steps
end

local function validateTransactionStepAtUndoBoundary(step, stepIndex)
    local previousMode = transactionMode
    transactionMode = "validate"
    local ok, resultOrError = pcall(
        invokeActionHandler,
        step.action,
        step.payload
    )
    transactionMode = previousMode
    if ok then
        if type(resultOrError) == "table"
            and resultOrError.changedCount == 0
            and resultOrError.undoRecordCount == 0
            and resultOrError.verified == true then
            return false
        end
        raiseBridgeError(
            "TRANSACTION_PREFLIGHT_INCOMPLETE",
            "A transaction step did not reach its validated undo boundary",
            { stepIndex = stepIndex, action = step.action }
        )
    end
    if resultOrError ~= TRANSACTION_VALIDATION_SENTINEL then
        error(resultOrError, 0)
    end
    return true
end

local function preflightTransaction(steps)
    local scopes = {}
    local dependentStepCount = 0
    local plannedIndependentChangeCount = 0
    for index = 1, #steps do
        local step = steps[index]
        if #steps > 1
            and (step.action == "delete_track"
                or step.action == "delete_note_group"
                or step.action == "delete_group_reference") then
            raiseBridgeError(
                "TRANSACTION_SCOPE_CONFLICT",
                "Index-shifting deletes must be the only step in a generic transaction",
                {
                    stepIndex = index,
                    action = step.action
                }
            )
        end
        if step.dependencyCount > 0 then
            dependentStepCount = dependentStepCount + 1
        else
            local scope = transactionScopeKey(step.action, step.payload)
            if scope and scopes[scope] then
                raiseBridgeError(
                    "TRANSACTION_SCOPE_CONFLICT",
                    "Independent transaction steps may not mutate the same guarded scope twice",
                    {
                        scope = scope,
                        firstStepIndex = scopes[scope],
                        stepIndex = index,
                        action = step.action
                    }
                )
            end
            if scope then scopes[scope] = index end

            local ok, resultOrError = pcall(
                validateTransactionStepAtUndoBoundary,
                step,
                index
            )
            if not ok then
                if type(resultOrError) == "table"
                    and getmetatable(resultOrError) == BRIDGE_ERROR_MT then
                    raiseBridgeError(
                        resultOrError.code or "TRANSACTION_PREFLIGHT_FAILED",
                        resultOrError.message or "Transaction preflight failed",
                        {
                            stepIndex = index,
                            action = step.action,
                            causeDetails = resultOrError.details or JSON_NULL
                        }
                    )
                end
                raiseBridgeError(
                    "TRANSACTION_PREFLIGHT_FAILED",
                    "Transaction preflight failed before any project change",
                    {
                        stepIndex = index,
                        action = step.action,
                        cause = tostring(resultOrError)
                    }
                )
            end
            step.preflightWillMutate = resultOrError
            if resultOrError then
                plannedIndependentChangeCount =
                    plannedIndependentChangeCount + 1
            end
        end
    end
    return {
        dependentStepCount = dependentStepCount,
        fullyPreflightedBeforeWrite = dependentStepCount == 0,
        plannedIndependentChangeCount =
            plannedIndependentChangeCount
    }
end

local function resolveResultReferences(value, results, path, errorCode)
    if value == JSON_NULL or type(value) ~= "table" then
        return value
    end
    if isObject(value) and isProvided(value["$result"]) then
        local keyCount = 0
        for _key, _nested in pairs(value) do keyCount = keyCount + 1 end
        if keyCount ~= 1 then
            raiseBridgeError(
                errorCode or "INVALID_TRANSACTION_REFERENCE",
                "$result must be the only field in a result-reference object",
                { path = path }
            )
        end
        local reference = requireObject(value["$result"], path .. ".$result")
        local stepIndex = requireInteger(
            reference.step,
            path .. ".$result.step",
            1,
            #results
        )
        local segments = requireArray(
            reference.path,
            path .. ".$result.path",
            0,
            16
        )
        local current = results[stepIndex]
        for segmentIndex = 1, #segments do
            local segment = segments[segmentIndex]
            if type(segment) ~= "string"
                and (type(segment) ~= "number" or segment % 1 ~= 0) then
                raiseBridgeError(
                    errorCode or "INVALID_TRANSACTION_REFERENCE",
                    "A result-reference path segment must be a string or integer"
                )
            end
            if type(current) ~= "table" or current[segment] == nil then
                raiseBridgeError(
                    errorCode or "INVALID_TRANSACTION_REFERENCE",
                    "A result-reference path does not exist",
                    {
                        stepIndex = stepIndex,
                        pathIndex = segmentIndex,
                        segment = segment
                    }
                )
            end
            current = current[segment]
        end
        return current
    end
    if isSequentialArray(value) then
        local result = json.array()
        for index = 1, #value do
            result[index] = resolveResultReferences(
                value[index],
                results,
                path .. "[" .. index .. "]",
                errorCode
            )
        end
        return result
    end
    local result = {}
    for key, nested in pairs(value) do
        result[key] = resolveResultReferences(
            nested,
            results,
            path .. "." .. tostring(key),
            errorCode
        )
    end
    return result
end

local function executeTransactionSteps(steps)
    local preflight = preflightTransaction(steps)
    local project = SV:getProject()
    if not project then
        raiseBridgeError("PROJECT_UNAVAILABLE", "No Synthesizer V project is open")
    end
    local results = json.array()
    local completedStepCount = 0
    local changedStepCount = 0
    local undoOpened = false
    local failedStepIndex = nil
    local failedAction = nil
    local failurePhase = nil
    local ok, resultOrError = xpcall(function()
        for index = 1, #steps do
            local rawStep = steps[index]
            failedStepIndex = index
            failedAction = rawStep.action
            local step = rawStep
            local willMutate = rawStep.preflightWillMutate == true
            if rawStep.dependencyCount > 0 then
                failurePhase = "resolveDependencies"
                runtimeState.writeCrashBreadcrumb(
                    "apply_transaction",
                    "resolveDependencies.step." .. tostring(index) .. ".before"
                )
                step = {
                    action = rawStep.action,
                    payload = resolveResultReferences(
                        rawStep.payload,
                        results,
                        "steps[" .. index .. "].payload",
                        "INVALID_TRANSACTION_REFERENCE"
                    ),
                    dependencyCount = rawStep.dependencyCount
                }
                failurePhase = "dependentPreflight"
                runtimeState.writeCrashBreadcrumb(
                    "apply_transaction",
                    "dependentPreflight.step." .. tostring(index) .. ".before"
                )
                willMutate =
                    validateTransactionStepAtUndoBoundary(step, index)
                runtimeState.writeCrashBreadcrumb(
                    "apply_transaction",
                    "dependentPreflight.step." .. tostring(index) .. ".after"
                )
            end
            if willMutate and not undoOpened then
                transactionMode = nil
                createUndoRecord(project)
                undoOpened = true
            end
            failurePhase = "execute"
            transactionMode = "execute"
            runtimeState.writeCrashBreadcrumb(
                "apply_transaction",
                "execute.step." .. tostring(index) .. ".before"
            )
            local stepResult =
                invokeActionHandler(step.action, step.payload)
            runtimeState.writeCrashBreadcrumb(
                "apply_transaction",
                "execute.step." .. tostring(index) .. ".after"
            )
            if type(stepResult) == "table" then
                stepResult.undoRecordCount = 0
            end
            results[#results + 1] = stepResult
            completedStepCount = index
            if willMutate then
                changedStepCount = changedStepCount + 1
            end
        end
        return results
    end, function(errorValue)
        return errorValue
    end)
    transactionMode = nil
    if not ok then
        local originalCode = nil
        local originalMessage = tostring(resultOrError)
        local originalDetails = JSON_NULL
        if type(resultOrError) == "table"
            and getmetatable(resultOrError) == BRIDGE_ERROR_MT then
            originalCode = resultOrError.code
            originalMessage = resultOrError.message or originalMessage
            originalDetails = resultOrError.details or JSON_NULL
        end
        local partialWritePossible =
            changedStepCount > 0
            or (failurePhase == "execute" and undoOpened)
        raiseBridgeError(
            "TRANSACTION_EXECUTION_FAILED",
            "A single-Undo transaction failed after execution began",
            {
                failedStepIndex = failedStepIndex or JSON_NULL,
                failedAction = failedAction or JSON_NULL,
                failurePhase = failurePhase or JSON_NULL,
                completedStepCount = completedStepCount,
                originalCode = originalCode or JSON_NULL,
                originalMessage = originalMessage,
                originalDetails = originalDetails,
                changedStepCount = changedStepCount,
                undoOpened = undoOpened,
                partialWritePossible = partialWritePossible,
                undoRequired = partialWritePossible,
                undoGuidance = partialWritePossible
                    and "Use SynthV Edit > Undo once to revert this transaction."
                    or JSON_NULL
            }
        )
    end
    preflight.changedStepCount = changedStepCount
    preflight.undoRecordCount = undoOpened and 1 or 0
    preflight.verified = true
    return results, preflight
end

function handlers.apply_transaction(payload)
    payload = requireObject(payload, "payload")
    local summary = requireString(payload.summary, "summary", false)
    local steps = validateTransactionSteps(payload.steps, "steps", true)
    local rawRollbackSteps = nil
    if isProvided(payload.rollbackSteps) then
        rawRollbackSteps = validateTransactionSteps(
            payload.rollbackSteps,
            "rollbackSteps",
            false
        )
    end
    local results, execution = executeTransactionSteps(steps)
    runtimeState.transactionRevision = runtimeState.transactionRevision + 1
    local transactionId =
        SESSION_TOKEN .. "-tx-" .. tostring(runtimeState.transactionRevision)
    local rollbackAvailable = false
    local rollbackError = nil
    if rawRollbackSteps and #rawRollbackSteps > 0 then
        local resolvedRollback = json.array()
        local resolvedOk, resolvedOrError = pcall(function()
            for index = 1, #rawRollbackSteps do
                resolvedRollback[index] = {
                    action = rawRollbackSteps[index].action,
                    payload = resolveResultReferences(
                        rawRollbackSteps[index].payload,
                        results,
                        "rollbackSteps[" .. index .. "].payload",
                        "INVALID_ROLLBACK_REFERENCE"
                    )
                }
            end
        end)
        if resolvedOk then
            runtimeState.rollbackTransactions[transactionId] = {
                projectFile = SV:getProject():getFileName() or "",
                summary = summary,
                steps = resolvedRollback,
                createdAtEpochMs = os.time() * 1000
            }
            rollbackAvailable = true
        else
            rollbackError = tostring(resolvedOrError)
        end
    end
    return {
        transactionId = transactionId,
        summary = summary,
        stepCount = #steps,
        results = results,
        rollbackAvailable = rollbackAvailable,
        rollbackError = rollbackError or JSON_NULL,
        changedCount = execution.changedStepCount,
        undoRecordCount = execution.undoRecordCount,
        verified = execution.verified,
        atomicity = "singleUndoRecord",
        dependentStepCount = execution.dependentStepCount,
        fullyPreflightedBeforeWrite = execution.fullyPreflightedBeforeWrite
    }
end

function handlers.rollback_transaction(payload)
    payload = requireObject(payload, "payload")
    local transactionId =
        requireString(payload.transactionId, "transactionId", false)
    local stored = runtimeState.rollbackTransactions[transactionId]
    if not stored then
        raiseBridgeError(
            "ROLLBACK_NOT_AVAILABLE",
            "No rollback steps are available for this transaction in the current Bridge session",
            { transactionId = transactionId }
        )
    end
    local project = SV:getProject()
    local projectFile = project and (project:getFileName() or "") or ""
    if projectFile ~= stored.projectFile then
        raiseBridgeError(
            "ROLLBACK_PROJECT_MISMATCH",
            "The rollback belongs to a different SynthV project",
            {
                transactionId = transactionId,
                expectedProjectFile = stored.projectFile,
                actualProjectFile = projectFile
            }
        )
    end
    local steps = validateTransactionSteps(
        stored.steps,
        "storedRollbackSteps",
        false
    )
    local results, execution = executeTransactionSteps(steps)
    runtimeState.rollbackTransactions[transactionId] = nil
    return {
        transactionId = transactionId,
        rolledBack = true,
        originalSummary = stored.summary,
        stepCount = #steps,
        results = results,
        changedCount = execution.changedStepCount,
        undoRecordCount = execution.undoRecordCount,
        verified = execution.verified,
        atomicity = "singleUndoRecord",
        dependentStepCount = execution.dependentStepCount,
        fullyPreflightedBeforeWrite = execution.fullyPreflightedBeforeWrite
    }
end

local function validateRequest(request)
    request = requireObject(request, "request")
    if request.v ~= PROTOCOL_VERSION then
        local actualVersion = request.v
        if actualVersion == nil then
            actualVersion = request.protocolVersion
        end
        raiseBridgeError("PROTOCOL_MISMATCH", "Unsupported bridge protocol version", {
            expected = PROTOCOL_VERSION,
            actual = actualVersion
        })
    end
    local requestId = requireString(request.id, "id", false)
    if not requestId:match("^[A-Za-z0-9_-]+$")
        or #requestId < 8
        or #requestId > 64 then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "id must be an 8-64 character base64url identifier"
        )
    end
    local traceId = requireString(request.t, "t", false)
    if not traceId:match("^[A-Za-z0-9_-]+$")
        or #traceId < 8
        or #traceId > 64 then
        raiseBridgeError(
            "INVALID_ARGUMENT",
            "t must be an 8-64 character base64url trace identifier"
        )
    end
    local action = requireString(request.a, "a", false)
    local payload = requireObject(request.p, "p")
    local handler = handlers[action]
    if not handler then
        raiseBridgeError("UNKNOWN_ACTION", "Unsupported bridge action", { action = action })
    end
    local expectedExecutorBuildId = requireString(request.b, "b", false)
    local scriptDataWrite = action == "script_data"
        and (payload.operation == "set" or payload.operation == "remove")
    if expectedExecutorBuildId ~= EXECUTOR_BUILD_ID
        and (PROJECT_WRITE_ACTIONS[action] or scriptDataWrite) then
        raiseBridgeError(
            "BUILD_MISMATCH",
            "Node and SynthV executor builds do not match",
            {
                expectedExecutorBuildId = expectedExecutorBuildId,
                actualExecutorBuildId = EXECUTOR_BUILD_ID,
                requiredAction = "reinstall_or_reload_bridge"
            }
        )
    end
    return requestId, traceId, handler, payload, action
end

PROJECT_WRITE_ACTIONS = {
    set_time_axis = true,
    create_note_group = true,
    clone_note_group = true,
    delete_note_group = true,
    add_group_reference = true,
    clone_group_reference = true,
    add_track = true,
    update_track = true,
    clone_track = true,
    clone_track_shell = true,
    delete_track = true,
    update_group = true,
    set_group_voice = true,
    copy_group_voice = true,
    apply_group_tuning = true,
    delete_group_reference = true,
    add_notes = true,
    edit_notes = true,
    transform_notes = true,
    set_note_phoneme_properties = true,
    delete_notes = true,
    generate_note_retake = true,
    activate_note_retake = true,
    delete_note_retake = true,
    add_pitch_controls = true,
    edit_pitch_controls = true,
    delete_pitch_controls = true,
    simplify_automation = true,
    set_automation_points = true,
    clear_automation = true,
    set_track_mixer = true,
    apply_transaction = true,
    rollback_transaction = true,
    create_harmony_track = true,
    humanize_notes = true,
    apply_expression_preset = true,
    fit_lyrics = true
}

local function processRequestFile()
    if not fileExists(REQUEST_FILE) then
        return false
    end
    if fileExists(PROCESSING_FILE) then
        return false
    end

    local claimed, claimError = os.rename(REQUEST_FILE, PROCESSING_FILE)
    if not claimed then
        if fileExists(REQUEST_FILE) then
            writeStatus("error", "Unable to claim request: " .. tostring(claimError))
        end
        return false
    end

    local requestId = "invalid-request"
    local traceId = "invalid-trace"
    local processedAction = nil
    local processedPayload = nil
    beginRequestTelemetry()
    local ok, resultOrError = xpcall(function()
        local raw, readError = readFile(PROCESSING_FILE)
        if raw == nil then
            raiseBridgeError("IPC_READ_FAILED", "Unable to read claimed request", { cause = tostring(readError) })
        end
        local decodedOk, requestOrError = pcall(json.decode, raw)
        if not decodedOk then
            raiseBridgeError("INVALID_JSON", "Request is not valid JSON", { cause = tostring(requestOrError) })
        end
        if isObject(requestOrError) then
            if type(requestOrError.id) == "string" then
                requestId = requestOrError.id
            elseif requestOrError.protocolVersion ~= nil
                and type(requestOrError.requestId) == "string" then
                requestId = requestOrError.requestId
            end
            if type(requestOrError.t) == "string" then
                traceId = requestOrError.t
            end
        end
        local validatedRequestId, validatedTraceId, handler, payload, action =
            validateRequest(requestOrError)
        recordLuaStage("schema")
        requestId = validatedRequestId
        traceId = validatedTraceId
        runtimeState.currentRequestTraceId = validatedTraceId
        processedAction = action
        processedPayload = payload
        validateSharedGroupWriteSafety(action, payload)
        local result = handler(payload)
        local isScriptDataWrite = action == "script_data"
            and (payload.operation == "set" or payload.operation == "remove")
        if PROJECT_WRITE_ACTIONS[action] or isScriptDataWrite then
            if currentRequestTelemetry ~= nil
                and currentRequestTelemetry.seen.undoOpened then
                recordLuaStage("mutated")
            end
            recordLuaStage("verified")
        else
            recordLuaStage("freshRead")
        end
        return result
    end, normalizeError)

    if not ok then
        recordLuaStage("failed")
    end
    local telemetry = finishRequestTelemetry()
    if ok then
        if not (processedPayload and processedPayload._sidebarPlanId)
            and (PROJECT_WRITE_ACTIONS[processedAction]
            or (processedAction == "script_data"
                and processedPayload
                and (processedPayload.operation == "set" or processedPayload.operation == "remove")))
        then
        end
        writeResponse(requestId, traceId, true, resultOrError, telemetry)
    else
        writeResponse(requestId, traceId, false, resultOrError, telemetry)
    end
    if processedAction == "clone_group_reference"
        or processedAction == "apply_transaction"
        or processedAction == "rollback_transaction" then
        removeFile(PREFIX .. ".crash-breadcrumb.json")
    end
    runtimeState.currentRequestTraceId = nil
    currentRequestTelemetry = nil
    removeFile(PROCESSING_FILE)
    return true
end

local pollCount = 0
local stopped = false

local function performHotReload()
    local request = reloadRequested
    reloadRequested = nil
    if request == nil then
        return false
    end

    writeStatus("running", "Reloading the installed Bridge script.")
    local previousMain = main
    local loaded, loadError = pcall(request.loader)
    if not loaded then
        writeStatus("error", "Unable to load the installed Bridge script: " .. tostring(loadError))
        return false
    end

    local replacementMain = main
    if type(replacementMain) ~= "function" or replacementMain == previousMain then
        main = previousMain
        writeStatus("error", "The reloaded Bridge script did not define a replacement main().")
        return false
    end

    stopped = true
    local started, startError = pcall(replacementMain, {
        hotReload = true
    })
    if not started then
        stopped = false
        main = previousMain
        writeStatus("error", "The reloaded Bridge script failed to start: " .. tostring(startError))
        return false
    end
    return true
end

local function stopBridge(message)
    if stopped then
        return
    end
    stopped = true
    writeStatus("stopped", message)
    if ownsSession() then
        removeFile(SESSION_FILE)
    end
    SV:finish()
end

local function poll()
    if stopped then
        return
    end
    pollCount = pollCount + 1
    if (pollCount == 1 or pollCount % SESSION_CHECK_EVERY_POLLS == 0)
        and not ownsSession() then
        stopBridge("A newer SynthV Agent Bridge session replaced this one.")
        return
    end
    if fileExists(STOP_FILE) then
        removeFile(STOP_FILE)
        stopBridge("Shutdown requested by StopSynthVAgentBridge.lua.")
        return
    end

    processRequestFile()
    if fileExists(RELOAD_FILE) then
        removeFile(RELOAD_FILE)
        local queued, reloadError = pcall(prepareHotReload)
        if not queued then
            writeStatus("error", "Unable to prepare Bridge reload: " .. tostring(reloadError))
        end
    end
    if reloadRequested ~= nil and performHotReload() then
        return
    end
    if pollCount % HEARTBEAT_EVERY_POLLS == 0 then
        local wrote, statusError = writeStatus("running")
        if not wrote then
            stopBridge("Unable to write heartbeat: " .. tostring(statusError))
            return
        end
    end
    SV:setTimeout(POLL_INTERVAL_MS, poll)
end

function getClientInfo()
    return {
        name = SCRIPT_NAME,
        author = "Pengjie Zhou",
        category = "SynthV Agent Bridge",
        versionNumber = 6,
        minEditorVersion = MIN_EDITOR_VERSION
    }
end

function getTranslations(_languageCode)
    return {}
end

function main(options)
    local hotReload = type(options) == "table" and options.hotReload == true
    removeFile(STOP_FILE)
    removeFile(RELOAD_FILE)
    -- Never execute a command left by an older bridge session.
    removeFile(REQUEST_FILE)
    removeFile(PROCESSING_FILE)
    if not hotReload then
        removeFile(RESPONSE_FILE)
    end

    local sessionOk, sessionError = writeSessionFile()
    if not sessionOk then
        SV:showMessageBox(SCRIPT_NAME, "Unable to start bridge session: " .. tostring(sessionError))
        SV:finish()
        return
    end

    local statusOk, statusError = writeStatus("running")
    if not statusOk then
        SV:showMessageBox(SCRIPT_NAME, "Unable to write bridge status: " .. tostring(statusError))
        removeFile(SESSION_FILE)
        SV:finish()
        return
    end

    registerSelectionObservers()
    SV:print(string.format("%s v%s started. IPC directory: %s", SCRIPT_NAME, BRIDGE_VERSION, IPC_DIRECTORY))
    poll()
end
