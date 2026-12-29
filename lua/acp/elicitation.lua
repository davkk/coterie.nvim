local M = {}

local managers = setmetatable({}, { __mode = "k" })
local global_group = "acp_question_global"

local KNOWN_FORMATS = {
    email = true,
    uri = true,
    date = true,
    ["date-time"] = true,
    time = true,
}

local function one_line(text, max_chars)
    text = tostring(text or ""):gsub("%s+", " "):match "^%s*(.-)%s*$"
    if max_chars and #text > max_chars then text = text:sub(1, max_chars - 3) .. "..." end
    return text
end

local function id_key(id) return type(id) .. ":" .. tostring(id) end

local function natural_tokens(s)
    local out, pos = {}, 1
    while pos <= #s do
        local a, b = s:find("%d+", pos)
        if not a then
            out[#out + 1] = { text = s:sub(pos) }
            break
        end
        if a > pos then out[#out + 1] = { text = s:sub(pos, a - 1) } end
        out[#out + 1] = { num = tonumber(s:sub(a, b)), text = s:sub(a, b) }
        pos = b + 1
    end
    return out
end

local function natural_less(a, b)
    local ta, tb = natural_tokens(a), natural_tokens(b)
    for i = 1, math.max(#ta, #tb) do
        local x, y = ta[i], tb[i]
        if not x then return true end
        if not y then return false end
        if x.num ~= nil and y.num ~= nil then
            if x.num ~= y.num then return x.num < y.num end
        elseif x.num ~= nil then
            return true
        elseif y.num ~= nil then
            return false
        elseif x.text ~= y.text then
            return x.text < y.text
        end
    end
    return a < b
end

local function normalize_enum_option(entry, source, index)
    if type(entry) == "table" then
        if entry.const == nil or entry.const == vim.NIL then
            return nil, source .. "[" .. index .. "] must be a scalar or an object with const"
        end
        local value = entry.const
        local label = type(entry.title) == "string" and entry.title ~= "" and entry.title or tostring(value)
        local description = type(entry.description) == "string" and entry.description or nil
        return {
            value = value,
            value_text = tostring(value),
            label = label,
            description = description,
        }
    end
    if entry == nil or entry == vim.NIL or type(entry) == "function" or type(entry) == "thread" then
        return nil, source .. "[" .. index .. "] must be a scalar enum value"
    end
    local text = tostring(entry)
    return { value = entry, value_text = text, label = text }
end

local function normalize_enum(list, source)
    if type(list) ~= "table" or not vim.islist(list) then return nil, source .. " must be an array" end
    if #list == 0 then return nil, source .. " must not be empty" end
    local options = {}
    for i, entry in ipairs(list) do
        local option, err = normalize_enum_option(entry, source, i)
        if not option then return nil, err end
        options[#options + 1] = option
    end
    return options
end

local function normalize_const_options(list, source)
    if type(list) ~= "table" or not vim.islist(list) then return nil, source .. " must be an array" end
    if #list == 0 then return nil, source .. " must not be empty" end
    local options = {}
    for i, entry in ipairs(list) do
        if type(entry) ~= "table" then return nil, source .. "[" .. i .. "] must be an object with const" end
        if entry.const == nil or entry.const == vim.NIL then return nil, source .. "[" .. i .. "] must have const" end
        local value = entry.const
        local label = type(entry.title) == "string" and entry.title ~= "" and entry.title or tostring(value)
        local description = type(entry.description) == "string" and entry.description or nil
        options[#options + 1] = {
            value = value,
            value_text = tostring(value),
            label = label,
            description = description,
        }
    end
    return options
end

local function scalar_default(raw, wanted)
    local value = raw.default
    if value == nil or value == vim.NIL then return nil end
    if wanted == "string" then
        if type(value) == "string" then return value end
        if type(value) == "number" or type(value) == "boolean" then return tostring(value) end
    elseif wanted == "number" or wanted == "integer" then
        if type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge then
            if wanted == "integer" and value % 1 ~= 0 then return nil end
            return value
        end
    elseif wanted == "boolean" then
        if type(value) == "boolean" then return value end
    elseif wanted == "array" then
        if type(value) == "table" and vim.islist(value) then
            local copy = {}
            for _, item in ipairs(value) do
                if type(item) == "string" or type(item) == "number" or type(item) == "boolean" then
                    copy[#copy + 1] = item
                end
            end
            return copy
        end
    end
    return nil
end

local function normalize_string_property(raw, field, key)
    if raw.enum ~= nil and raw.oneOf ~= nil then
        return nil, "property '" .. key .. "' cannot set both enum and oneOf"
    end
    local sources = 0
    if raw.enum ~= nil then sources = sources + 1 end
    if raw.oneOf ~= nil then sources = sources + 1 end
    if raw.anyOf ~= nil then sources = sources + 1 end
    if sources > 1 then return nil, "property '" .. key .. "' has conflicting choice definitions" end
    if raw.enum ~= nil then
        local options, err = normalize_enum(raw.enum, "property '" .. key .. "' enum")
        if not options then return nil, err end
        field.options = options
    elseif raw.oneOf ~= nil then
        local options, err = normalize_const_options(raw.oneOf, "property '" .. key .. "' oneOf")
        if not options then return nil, err end
        field.options = options
    elseif raw.anyOf ~= nil then
        local options, err = normalize_const_options(raw.anyOf, "property '" .. key .. "' anyOf")
        if not options then return nil, err end
        field.options = options
    end
    for _, name in ipairs { "minLength", "maxLength" } do
        local value = raw[name]
        if value ~= nil and value ~= vim.NIL then
            if type(value) ~= "number" or value < 0 or value % 1 ~= 0 then
                return nil, "property '" .. key .. "' " .. name .. " must be a non-negative integer"
            end
        end
    end
    field.min_length = raw.minLength ~= vim.NIL and raw.minLength or nil
    field.max_length = raw.maxLength ~= vim.NIL and raw.maxLength or nil
    if field.min_length and field.max_length and field.min_length > field.max_length then
        return nil, "property '" .. key .. "' minLength exceeds maxLength"
    end
    if type(raw.format) == "string" and KNOWN_FORMATS[raw.format] then field.format = raw.format end
    field.default = scalar_default(raw, "string")
    return field
end

local function normalize_numeric_property(raw, field, key)
    for _, name in ipairs { "minimum", "maximum" } do
        local value = raw[name]
        if value ~= nil and value ~= vim.NIL then
            if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
                return nil, "property '" .. key .. "' " .. name .. " must be a number"
            end
        end
    end
    field.min = raw.minimum ~= vim.NIL and raw.minimum or nil
    field.max = raw.maximum ~= vim.NIL and raw.maximum or nil
    if field.min and field.max and field.min > field.max then
        return nil, "property '" .. key .. "' minimum exceeds maximum"
    end
    field.default = scalar_default(raw, field.type)
    return field
end

local function normalize_boolean_property(raw, field)
    field.default = scalar_default(raw, "boolean")
    field.options = {
        { value = true, value_text = "yes", label = "yes" },
        { value = false, value_text = "no", label = "no" },
    }
    return field
end

local function normalize_array_property(raw, field, key)
    local items = raw.items
    if type(items) ~= "table" then return nil, "array property '" .. key .. "' requires an items schema" end
    if items.type ~= nil and items.type ~= vim.NIL and items.type ~= "string" then
        return nil, "array property '" .. key .. "' has unsupported item type: " .. tostring(items.type)
    end
    if items.enum ~= nil and (items.oneOf ~= nil or items.anyOf ~= nil) then
        return nil, "array property '" .. key .. "' items cannot set both enum and oneOf/anyOf"
    end
    if items.oneOf ~= nil and items.anyOf ~= nil then
        return nil, "array property '" .. key .. "' items has conflicting oneOf and anyOf"
    end
    if items.enum ~= nil then
        local options, err = normalize_enum(items.enum, "property '" .. key .. "' items.enum")
        if not options then return nil, err end
        field.options = options
    elseif items.oneOf ~= nil then
        local options, err = normalize_const_options(items.oneOf, "property '" .. key .. "' items.oneOf")
        if not options then return nil, err end
        field.options = options
    elseif items.anyOf ~= nil then
        local options, err = normalize_const_options(items.anyOf, "property '" .. key .. "' items.anyOf")
        if not options then return nil, err end
        field.options = options
    else
        return nil, "array property '" .. key .. "' items must define enum or anyOf/oneOf"
    end
    for _, name in ipairs { "minItems", "maxItems" } do
        local value = raw[name]
        if value ~= nil and value ~= vim.NIL then
            if type(value) ~= "number" or value < 0 or value % 1 ~= 0 then
                return nil, "property '" .. key .. "' " .. name .. " must be a non-negative integer"
            end
        end
    end
    field.min_items = raw.minItems ~= vim.NIL and raw.minItems or nil
    field.max_items = raw.maxItems ~= vim.NIL and raw.maxItems or nil
    if field.min_items and field.max_items and field.min_items > field.max_items then
        return nil, "property '" .. key .. "' minItems exceeds maxItems"
    end
    field.default = scalar_default(raw, "array")
    return field
end

local function normalize_property(key, raw, required)
    if type(raw) ~= "table" then return nil, "property '" .. key .. "' must be an object", nil end
    local typ = raw.type
    if type(typ) ~= "string" then
        return nil, "property '" .. key .. "' has missing or unknown type: " .. tostring(typ), tostring(typ)
    end
    if typ ~= "string" and typ ~= "number" and typ ~= "integer" and typ ~= "boolean" and typ ~= "array" then
        return nil, "property '" .. key .. "' has unknown type: " .. typ, typ
    end
    local title = type(raw.title) == "string" and raw.title ~= "" and raw.title or key
    local description = type(raw.description) == "string" and raw.description ~= "" and raw.description or nil
    local field = {
        key = key,
        title = title,
        description = description,
        required = required,
        type = typ,
        raw = raw,
    }
    local err
    if typ == "string" then
        field, err = normalize_string_property(raw, field, key)
    elseif typ == "number" or typ == "integer" then
        field, err = normalize_numeric_property(raw, field, key)
    elseif typ == "boolean" then
        field, err = normalize_boolean_property(raw, field)
    elseif typ == "array" then
        field, err = normalize_array_property(raw, field, key)
    end
    if not field then return nil, err, nil end
    return field
end

local function note_parent(field)
    if field.required or field.type ~= "string" or field.options then return end
    local meta = field.raw._meta
    if type(meta) == "table" then
        for _, tag in pairs(meta) do
            if type(tag) == "table" and tag.role == "user_note" then return tag.questionId end
        end
    end
    if field.title == "Additional answer or note" then return field.key:match "^(.+)_note%d*$" end
end

local function group_questions(fields)
    local choices, questions = {}, {}
    for _, field in ipairs(fields) do
        if field.options then choices[field.key] = field end
    end
    for _, field in ipairs(fields) do
        local parent = choices[note_parent(field)]
        if parent and not parent.note then
            parent.note = field
        else
            questions[#questions + 1] = field
        end
    end
    return questions
end

function M.normalize(params)
    if type(params) ~= "table" then return nil, "malformed elicitation params" end
    if params.mode ~= "form" then
        local mode = params.mode == nil and "missing" or tostring(params.mode)
        return nil, "unsupported elicitation mode: " .. mode
    end
    local schema = params.requestedSchema
    if type(schema) ~= "table" or schema == vim.NIL then
        return nil, "malformed elicitation schema: requestedSchema must be an object"
    end
    if schema.type ~= "object" then
        return nil, "malformed elicitation schema: requestedSchema.type must be 'object'"
    end
    if type(schema.properties) ~= "table" or schema.properties == vim.NIL then
        return nil, "malformed elicitation schema: requestedSchema.properties must be an object"
    end
    if vim.islist(schema.properties) and #schema.properties > 0 then
        return nil, "malformed elicitation schema: requestedSchema.properties must be an object"
    end
    local required_set = {}
    if schema.required ~= nil and schema.required ~= vim.NIL then
        if type(schema.required) ~= "table" or not vim.islist(schema.required) then
            return nil, "malformed elicitation schema: requestedSchema.required must be an array"
        end
        for _, key in ipairs(schema.required) do
            if type(key) ~= "string" or key == "" then
                return nil, "malformed elicitation schema: required keys must be non-empty strings"
            end
            if type(schema.properties[key]) ~= "table" or schema.properties[key] == vim.NIL then
                return nil, "malformed elicitation schema: required property '" .. key .. "' is missing from properties"
            end
            required_set[key] = true
        end
    end
    local keys = {}
    for key, raw in pairs(schema.properties) do
        if type(key) ~= "string" or key == "" then
            return nil, "malformed elicitation schema: property keys must be non-empty strings"
        end
        if type(raw) ~= "table" or raw == vim.NIL then
            return nil, "malformed elicitation schema: property '" .. key .. "' must be an object"
        end
        keys[#keys + 1] = key
    end
    local order = schema.propertyOrder or schema.propertiesOrder
    if type(order) == "table" and vim.islist(order) then
        local order_map = {}
        for idx, k in ipairs(order) do
            if type(k) == "string" and not order_map[k] then order_map[k] = idx end
        end
        table.sort(keys, function(a, b)
            local ia, ib = order_map[a], order_map[b]
            if ia and ib then return ia < ib end
            if ia then return true end
            if ib then return false end
            return natural_less(a, b)
        end)
    else
        table.sort(keys, natural_less)
    end
    local fields, skipped = {}, {}
    for _, key in ipairs(keys) do
        local required = required_set[key] == true
        local field, err, unsupported = normalize_property(key, schema.properties[key], required)
        if field then
            fields[#fields + 1] = field
        elseif not required and unsupported ~= nil then
            skipped[#skipped + 1] = key
        else
            return nil, "malformed elicitation schema: " .. tostring(err)
        end
    end
    local message = type(params.message) == "string" and params.message or ""
    return { message = message, fields = group_questions(fields), skipped = skipped }
end

local function value_text(field, value)
    if value == nil then return "" end
    if field.type == "boolean" then return value and "yes" or "no" end
    if field.type == "array" then
        if type(value) ~= "table" then return tostring(value) end
        local parts = {}
        for _, item in ipairs(value) do
            local matched
            for _, option in ipairs(field.options or {}) do
                if option.value == item or option.value_text == tostring(item) then
                    matched = option
                    break
                end
            end
            parts[#parts + 1] = matched and matched.value_text or tostring(item)
        end
        return table.concat(parts, ", ")
    end
    return tostring(value)
end

local function option_display(option)
    local text = tostring(option.label)
    if option.description and option.description ~= "" then text = text .. " · " .. one_line(option.description) end
    return text
end

local function option_checked(field, option)
    local default = field.default
    if default == nil then return false end
    if field.type == "array" then
        if type(default) ~= "table" then return false end
        for _, item in ipairs(default) do
            if option.value == item or option.value_text == tostring(item) then return true end
        end
        return false
    end
    return option.value == default
        or option.value_text == tostring(default)
        or tostring(option.label) == tostring(default)
end

local function render_choices(field)
    local labels = {}
    for _, option in ipairs(field.options or {}) do
        labels[#labels + 1] = option.label
    end
    if field.type == "array" then return "one or more of " .. table.concat(labels, ", ") end
    return "one of " .. table.concat(labels, ", ")
end

local function render_answer_hint(field)
    if field.options then return render_choices(field) end
    if field.type == "boolean" then return "yes/no" end
    if field.type == "number" or field.type == "integer" then
        local extra = {}
        if field.min ~= nil then extra[#extra + 1] = "min " .. tostring(field.min) end
        if field.max ~= nil then extra[#extra + 1] = "max " .. tostring(field.max) end
        if #extra > 0 then return field.type .. ", " .. table.concat(extra, ", ") end
        return field.type
    end
    if field.type == "string" then
        local extra = {}
        if field.format then extra[#extra + 1] = field.format end
        if field.min_length then extra[#extra + 1] = "min " .. tostring(field.min_length) .. " chars" end
        if field.max_length then extra[#extra + 1] = "max " .. tostring(field.max_length) .. " chars" end
        if #extra > 0 then return "string, " .. table.concat(extra, ", ") end
    end
    return nil
end

local function input_line(field, label)
    local hint = render_answer_hint(field)
    if hint then label = label .. " (" .. hint .. ")" end
    return label .. ": " .. value_text(field, field.default)
end

function M.result_text(record, result)
    local parts = {}
    if result.action == "accept" then
        for _, field in ipairs(record.doc.fields) do
            local value = result.content[field.key]
            local note = field.note and result.content[field.note.key]
            local lines = { "Question: " .. one_line(field.title) }
            if value ~= nil and value ~= vim.NIL then lines[#lines + 1] = "Answer: " .. value_text(field, value) end
            if note then lines[#lines + 1] = "Note: " .. note end
            if #lines > 1 then parts[#parts + 1] = table.concat(lines, "\n") end
        end
    end
    if #parts == 0 then
        local status = ({ accept = "accepted", decline = "declined", cancel = "cancelled" })[result.action]
        local message = one_line(record.message)
        return "Question " .. status .. (message ~= "" and (": " .. message) or "")
    end
    if record.context.message ~= "" then table.insert(parts, 1, record.context.message) end
    return table.concat(parts, "\n\n")
end

function M.render(doc, _context)
    local lines, answer_rows = {}, {}
    for index, field in ipairs(doc.fields or {}) do
        local first_option_row = nil
        local header = index .. ". **" .. tostring(field.title):gsub("%s+", " ") .. "**"
        if field.required then header = header .. " (required)" end
        lines[#lines + 1] = header
        if field.description then
            for _, desc_line in ipairs(vim.split(field.description, "\n", { plain = true })) do
                lines[#lines + 1] = desc_line
            end
        end
        if field.options and #field.options > 0 then
            for _, option in ipairs(field.options) do
                local mark = option_checked(field, option) and "x" or " "
                lines[#lines + 1] = "- [" .. mark .. "] " .. option_display(option)
                if first_option_row == nil then first_option_row = #lines end
            end
            answer_rows[field.key] = first_option_row
            if field.note then
                if field.note.description then lines[#lines + 1] = one_line(field.note.description) end
                lines[#lines + 1] = input_line(field.note, "Note")
                answer_rows[field.note.key] = #lines
            end
        else
            lines[#lines + 1] = input_line(field, "Answer")
            answer_rows[field.key] = #lines
        end
        if index < #doc.fields then lines[#lines + 1] = "" end
    end
    if #lines == 0 then lines[1] = "" end
    return { lines = lines, answer_rows = answer_rows }
end

local function parse_integer(text)
    if not text:match "^[+-]?%d+$" then return nil end
    local n = tonumber(text)
    if not n or n ~= n or n == math.huge or n == -math.huge or n % 1 ~= 0 then return nil end
    return n
end

local function parse_number(text)
    local patterns = {
        "^[+-]?%d+$",
        "^[+-]?%d+%.%d+$",
        "^[+-]?%.%d+$",
        "^[+-]?%d+%.?%d*[eE][+-]?%d+$",
        "^[+-]?%.%d+[eE][+-]?%d+$",
    }
    local ok = false
    for _, pattern in ipairs(patterns) do
        if text:match(pattern) then
            ok = true
            break
        end
    end
    if not ok then return nil end
    local n = tonumber(text)
    if not n or n ~= n or n == math.huge or n == -math.huge then return nil end
    return n
end

local function validate_format(field, value)
    local format = field.format
    if not format then return true end
    if format == "email" then return value:match "^[^%s@]+@[^%s@]+%.[^%s@]+$" ~= nil end
    if format == "uri" then return value:match "^%a[%w+.-]*:%S+$" ~= nil end
    if format == "date" then
        local y, m, d = value:match "^(%d%d%d%d)%-(%d%d)%-(%d%d)$"
        if not y then return false end
        m, d = tonumber(m), tonumber(d)
        return m >= 1 and m <= 12 and d >= 1 and d <= 31
    end
    if format == "time" then
        local h, m, s = value:match "^(%d%d):(%d%d):?(%d%d)?$"
        if not h then return false end
        h, m = tonumber(h), tonumber(m)
        if s then s = tonumber(s) end
        return h >= 0 and h <= 23 and m >= 0 and m <= 59 and (s == nil or (s >= 0 and s <= 60))
    end
    if format == "date-time" then
        local date = value:match "^([^Tt ]+)[Tt ]"
        if not date or not value:match "[Tt ]%d%d:%d%d" then return false end
        if not validate_format({ format = "date" }, date) then return false end
        local time = value:match "[Tt ](.+)$"
        time = time:gsub("[Zz]$", ""):gsub("[+-]%d%d:?%d%d$", ""):gsub("%.%d+$", "")
        return validate_format({ format = "time" }, time)
    end
    return true
end

local function validate_string_value(field, value)
    local length = vim.fn.strchars(value)
    if field.min_length and length < field.min_length then
        return nil, "must be at least " .. tostring(field.min_length) .. " characters"
    end
    if field.max_length and length > field.max_length then
        return nil, "must be at most " .. tostring(field.max_length) .. " characters"
    end
    if not validate_format(field, value) then return nil, "must match format " .. tostring(field.format) end
    return value
end

local function expected_choices(field)
    local parts = {}
    for _, option in ipairs(field.options or {}) do
        if option.label == option.value_text then
            parts[#parts + 1] = option.label
        else
            parts[#parts + 1] = option.label .. " (" .. option.value_text .. ")"
        end
    end
    return table.concat(parts, ", ")
end

local function resolve_choice(field, text)
    local matches = {}
    for _, option in ipairs(field.options or {}) do
        if text == option.value_text or text == option.label then matches[#matches + 1] = option end
    end
    if #matches == 1 then return matches[1] end
    if #matches > 1 then
        local labels = {}
        for _, match in ipairs(matches) do
            labels[#labels + 1] = match.label
        end
        return nil, "ambiguous choice '" .. text .. "' matches: " .. table.concat(labels, ", ")
    end
    return nil, "unknown choice '" .. text .. "'; expected one of: " .. expected_choices(field)
end

local function parse_field(field, text)
    if field.type == "string" then
        local value = text
        if field.options then
            local option, err = resolve_choice(field, text)
            if not option then return nil, err end
            value = tostring(option.value)
        end
        return validate_string_value(field, value)
    end
    if field.type == "boolean" then
        local lower = text:lower()
        if lower == "yes" or lower == "true" then return true end
        if lower == "no" or lower == "false" then return false end
        return nil, "expected yes or no"
    end
    if field.type == "integer" or field.type == "number" then
        local value
        if field.type == "integer" then
            value = parse_integer(text)
        else
            value = parse_number(text)
        end
        if value == nil then return nil, field.type == "integer" and "expected an integer" or "expected a number" end
        if field.min ~= nil and value < field.min then return nil, "must be at least " .. tostring(field.min) end
        if field.max ~= nil and value > field.max then return nil, "must be at most " .. tostring(field.max) end
        return value
    end
    if field.type == "array" then
        local tokens = {}
        for token in text:gmatch "[^,]+" do
            local trimmed = vim.trim(token)
            if trimmed ~= "" then tokens[#tokens + 1] = trimmed end
        end
        if #tokens == 0 then return nil, "expected one or more choices" end
        local values, seen = {}, {}
        for _, token in ipairs(tokens) do
            local option, err = resolve_choice(field, token)
            if not option then return nil, err end
            if not seen[option] then
                seen[option] = true
                values[#values + 1] = option.value
            end
        end
        if field.min_items and #values < field.min_items then
            return nil, "select at least " .. tostring(field.min_items)
        end
        if field.max_items and #values > field.max_items then
            return nil, "select at most " .. tostring(field.max_items)
        end
        return values
    end
    return nil, "unsupported property type"
end

local function match_option(field, text)
    text = vim.trim(text)
    for _, option in ipairs(field.options or {}) do
        if text == option_display(option) or text == tostring(option.label) or text == option.value_text then
            return option
        end
    end
end

local function choice_error(field, row, message)
    return { row = row, key = field.key, message = field.title .. ": " .. message }
end

local function read_block(field, block)
    local sel = { marked = {}, marked_rows = {}, option_lines = 0, errors = {} }
    for _, line in ipairs(block.lines) do
        local box, rest = line.text:match "^%s*%-%s+%[([ xX])%]%s+(.*)$"
        if box and field.options then
            sel.option_lines = sel.option_lines + 1
            local option = match_option(field, rest)
            if not option then
                sel.errors[#sel.errors + 1] = choice_error(field, line.row, "unknown option '" .. vim.trim(rest) .. "'")
            elseif box:lower() == "x" then
                if not vim.tbl_contains(sel.marked, option) then sel.marked[#sel.marked + 1] = option end
                sel.marked_rows[#sel.marked_rows + 1] = line.row
            end
        end
        local answer = line.text:match "^%s*Answer[^:]*:%s*(.*)$"
        if answer then
            sel.answer_text = vim.trim(answer)
            sel.answer_row = line.row
        end
        if field.note then
            local note = line.text:match "^%s*Note:%s*(.*)$" or line.text:match "^%s*Note %b():%s*(.*)$"
            if note then
                sel.note_text = vim.trim(note)
                sel.note_row = line.row
            end
        end
    end
    return sel
end

local function add_assignment(assignments, key, value) assignments[#assignments + 1] = { key = key, value = value } end

local function resolve_array(field, block, sel)
    local errors, assignments = {}, {}
    local values = {}
    for _, option in ipairs(sel.marked) do
        values[#values + 1] = option.value
    end
    if #values == 0 then
        if field.required then
            local need = tostring(field.min_items or 1)
            errors[1] = choice_error(field, block.header_row, "select at least " .. need)
        end
        return assignments, errors
    end
    if field.min_items and #values < field.min_items then
        local row = sel.marked_rows[1] or block.header_row
        errors[1] = choice_error(field, row, "select at least " .. tostring(field.min_items))
        return assignments, errors
    end
    if field.max_items and #values > field.max_items then
        local row = sel.marked_rows[field.max_items + 1] or sel.marked_rows[#sel.marked_rows]
        errors[1] = choice_error(field, row, "select at most " .. tostring(field.max_items))
        return assignments, errors
    end
    add_assignment(assignments, field.key, values)
    return assignments, errors
end

local function resolve_boolean(field, block, sel)
    if #sel.marked == 0 then
        if field.required then return {}, { choice_error(field, block.header_row, "select yes or no") } end
        return {}, {}
    end
    if #sel.marked > 1 then return {}, { choice_error(field, sel.marked_rows[2], "select only one option") } end
    return { { key = field.key, value = sel.marked[1].value } }, {}
end

local function resolve_single_choice(field, block, sel)
    if #sel.marked == 0 then
        if field.required then return {}, { choice_error(field, block.header_row, "select one option") } end
        return {}, {}
    end
    if #sel.marked > 1 then return {}, { choice_error(field, sel.marked_rows[2], "select only one option") } end
    local value, err = validate_string_value(field, tostring(sel.marked[1].value))
    if err then return {}, { choice_error(field, sel.marked_rows[1], err) } end
    return { { key = field.key, value = value } }, {}
end

local function resolve_choices(field, block, sel)
    if field.type == "array" then return resolve_array(field, block, sel) end
    if field.type == "boolean" then return resolve_boolean(field, block, sel) end
    return resolve_single_choice(field, block, sel)
end

local function resolve_answer(field, block, sel)
    if not sel.answer_row then return {}, { choice_error(field, block.header_row, "missing Answer line") } end
    if sel.answer_text == "" then
        if field.required then return {}, { choice_error(field, sel.answer_row, "required answer is empty") } end
        return {}, {}
    end
    local value, err = parse_field(field, sel.answer_text)
    if err then return {}, { choice_error(field, sel.answer_row, err) } end
    return { { key = field.key, value = value } }, {}
end

local function parse_content(fields, blocks, content)
    local errors = {}
    for i, field in ipairs(fields) do
        local block = blocks[i]
        local sel = read_block(field, block)
        local assignments, errs
        if #sel.errors > 0 then
            assignments, errs = {}, sel.errors
        elseif field.options and sel.option_lines > 0 then
            assignments, errs = resolve_choices(field, block, sel)
        else
            assignments, errs = resolve_answer(field, block, sel)
        end
        if field.note and sel.note_text and sel.note_text ~= "" then
            local value, err = validate_string_value(field.note, sel.note_text)
            if err then
                errs[#errs + 1] = choice_error(field.note, sel.note_row, err)
            else
                add_assignment(assignments, field.note.key, value)
            end
        end
        for _, err in ipairs(errs) do
            errors[#errors + 1] = err
        end
        if #errs == 0 then
            for _, item in ipairs(assignments) do
                content[item.key] = item.value
            end
        end
    end
    return errors
end

function M.parse(doc, lines)
    local blocks = {}
    for i, line in ipairs(lines or {}) do
        if line:match "^%d+%.%s+%*%*" then
            blocks[#blocks + 1] = { header_row = i, lines = {} }
        elseif #blocks > 0 then
            local block = blocks[#blocks]
            block.lines[#block.lines + 1] = { row = i, text = line }
        end
    end
    local fields = doc.fields or {}
    if #blocks ~= #fields then
        local row = 1
        if #blocks < #fields and #blocks > 0 then
            row = blocks[#blocks].header_row
        elseif #blocks > #fields and #fields > 0 then
            row = blocks[#fields + 1].header_row
        end
        return nil,
            {
                {
                    row = row,
                    message = ("expected %d question headings, found %d"):format(#fields, #blocks),
                },
            }
    end
    local content = {}
    local errors = parse_content(fields, blocks, content)
    if #errors > 0 then return nil, errors end
    return content
end

local function build_context(opts, record)
    local ctx = type(opts.get_context) == "function" and opts.get_context(record) or {}
    ctx = type(ctx) == "table" and ctx or {}
    local info = ctx.agent_info
    local agent_name
    if type(info) == "table" then agent_name = info.title or info.name end
    if not agent_name or agent_name == "" then agent_name = ctx.harness or "agent" end
    local session = ctx.name or ctx.session_title or ctx.session_id or ctx.token
    local parts = { tostring(agent_name) }
    local harness = tostring(ctx.harness or "")
    if harness ~= "" and harness:lower() ~= parts[1]:lower() then parts[#parts + 1] = harness end
    if session and tostring(session) ~= "" then parts[#parts + 1] = tostring(session) end
    local message = one_line(record.message)
    local summary = message:gsub(" %(%+%d+ more%)$", "")
    for _, field in ipairs(record.doc.fields) do
        if summary == one_line(field.title) then
            message = ""
            break
        end
    end
    return {
        identity = table.concat(parts, " · "),
        token = ctx.token,
        session = session and tostring(session) or "",
        message = message,
    }
end

local function hide_ui(opts, record)
    if type(opts.hide_ui) == "function" then pcall(opts.hide_ui, record) end
end

---@class Coterie.QuestionManager
---@field active? table
---@field queue table[]
---@field by_key table
---@field state? Coterie.State
---@field closing? boolean
---@field opts table
local Manager = {}
Manager.__index = Manager

function M.new_manager(opts)
    local self = setmetatable({
        opts = opts or {},
        state = opts and opts.state or nil,
        active = nil,
        queue = {},
        by_key = {},
    }, Manager)
    if self.state then managers[self.state] = self end
    return self
end

function Manager:unregister(record)
    if self.by_key[record.key] == record then self.by_key[record.key] = nil end
    local conn = record.connection
    if conn and conn.questions and conn.questions[record.key] == record then conn.questions[record.key] = nil end
end

function Manager:remove_from_queue(record)
    for i, item in ipairs(self.queue) do
        if item == record then
            table.remove(self.queue, i)
            return
        end
    end
end

function Manager:show(record)
    if self.active or self.closing then
        record.state = "queued"
        self.queue[#self.queue + 1] = record
        return
    end
    self.active = record
    record.state = "active"
    record.context = build_context(self.opts, record)
    local ok_render, rendered = pcall(M.render, record.doc, record.context)
    record.rendered = ok_render and rendered or { lines = { "" }, answer_rows = {} }
    record.lines = vim.deepcopy(record.rendered.lines)
    local ok, err
    if type(self.opts.show_ui) == "function" then
        ok, err = pcall(self.opts.show_ui, record)
    else
        ok, err = false, "no question UI handler"
    end
    if not ok then
        vim.notify("ACP: could not show question: " .. tostring(err), vim.log.levels.ERROR)
        self:resolve(record, "decline", nil, { notice = false })
    end
end

function Manager:show_next()
    if self.active or self.closing then return end
    local record = table.remove(self.queue, 1)
    if record and not record.resolved then self:show(record) end
end

function Manager:enqueue(msg, params)
    local doc, err = M.normalize(params)
    if not doc then return nil, err end
    local record = {
        manager = self,
        request_id = msg.id,
        key = id_key(msg.id),
        message = doc.message,
        doc = doc,
        resolved = false,
        state = "queued",
    }
    local conn = self.state and self.state.connection
    record.connection = conn
    record.view = self.state and self.state.view or nil
    if conn then
        conn.questions = conn.questions or {}
        conn.questions[record.key] = record
    end
    self.by_key[record.key] = record
    self:show(record)
    return true
end

function Manager:resolve(record, action, content, opts)
    if not record or record.resolved then return false end
    opts = opts or {}
    record.resolved = true
    record.state = "resolved"
    self:unregister(record)
    if self.active == record then self.active = nil end
    self:remove_from_queue(record)
    hide_ui(self.opts, record)
    local result
    if action == "accept" then
        if type(content) ~= "table" or next(content) == nil then content = vim.empty_dict() end
        result = { action = "accept", content = content }
    else
        result = { action = action }
    end
    if opts.send ~= false then
        local can_send = true
        if type(self.opts.can_send) == "function" then can_send = self.opts.can_send(record) end
        if can_send and type(self.opts.respond) == "function" then
            local ok, err = pcall(self.opts.respond, record, result)
            if not ok then vim.notify("ACP: failed to answer question: " .. tostring(err), vim.log.levels.ERROR) end
        end
    end
    if opts.notice ~= false and type(self.opts.on_resolved) == "function" then
        pcall(self.opts.on_resolved, record, result)
    end
    if opts.show_next ~= false then self:show_next() end
    return true
end

function Manager:accept(record, lines)
    if not record or record.resolved or self.active ~= record then return false end
    lines = lines or record.lines or {}
    local content, errors = M.parse(record.doc, lines)
    if not content then return nil, errors end
    self:resolve(record, "accept", content)
    return true
end

function Manager:decline(record)
    if not record or record.resolved then return false end
    return self:resolve(record, "decline")
end

function Manager:decline_active()
    if not self.active then return false end
    return self:decline(self.active)
end

function Manager:cancel_active()
    if not self.active then return false end
    return self:resolve(self.active, "cancel")
end

function Manager:cancel_request(request_id)
    local key = id_key(request_id)
    local record = self.by_key[key]
    if not record then
        local conn = self.state and self.state.connection
        record = conn and conn.questions and conn.questions[key] or nil
    end
    if not record or record.resolved then return false end
    return self:resolve(record, "cancel")
end

function Manager:close_all(_reason, opts)
    opts = type(opts) == "table" and opts or {}
    local records = {}
    if self.active then records[#records + 1] = self.active end
    for _, record in ipairs(self.queue) do
        records[#records + 1] = record
    end
    self.active = nil
    self.queue = {}
    local count = 0
    for _, record in ipairs(records) do
        if not record.resolved then
            record.resolved = true
            record.state = "dismissed"
            self:unregister(record)
            hide_ui(self.opts, record)
            count = count + 1
            if opts.action then
                local can_send = type(self.opts.can_send) == "function" and self.opts.can_send(record) or false
                if can_send and type(self.opts.respond) == "function" then
                    pcall(self.opts.respond, record, { action = opts.action })
                end
            end
        end
    end
    self.by_key = {}
    if opts.forget and self.state then managers[self.state] = nil end
    return count
end

function M.dismiss(state, _reason, opts)
    local mgr = state and state._question_manager
    if not mgr then return 0 end
    return mgr:close_all(nil, opts)
end

function M.dismiss_all(_reason, opts)
    local list = {}
    for state, mgr in pairs(managers) do
        if state ~= nil and mgr then list[#list + 1] = mgr end
    end
    local count = 0
    for _, mgr in ipairs(list) do
        count = count + mgr:close_all(nil, opts)
    end
    return count
end

function M.route_cancel(conn, request_id)
    if not conn or request_id == nil then return false end
    local key = id_key(request_id)
    local record = conn.questions and conn.questions[key] or nil
    if not record or not record.manager then return false end
    return record.manager:cancel_request(request_id)
end

function M.summary(state)
    local mgr = state and state._question_manager
    if not mgr then return { pending = 0, queued = 0 } end
    local active = mgr.active
    return {
        pending = (active and 1 or 0) + #mgr.queue,
        queued = #mgr.queue,
        active = active and tostring(active.request_id) or nil,
        buffer = state and state.buf or nil,
        message = active and active.message or nil,
    }
end

local function manager_for_buffer(buf)
    if type(buf) ~= "number" then return nil end
    for state, mgr in pairs(managers) do
        if state and state.buf == buf then return mgr end
    end
end

function M.cancel_buffer(buf)
    local mgr = manager_for_buffer(buf)
    if not mgr then return false end
    return mgr:cancel_active()
end

function M.decline_buffer(buf)
    local mgr = manager_for_buffer(buf)
    if not mgr then return false end
    return mgr:decline_active()
end

M.id_key = id_key

local group = vim.api.nvim_create_augroup(global_group, { clear = true })
vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function() pcall(M.dismiss_all, "vim_leave") end,
})

return M
