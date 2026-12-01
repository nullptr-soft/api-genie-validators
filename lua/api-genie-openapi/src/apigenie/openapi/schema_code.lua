-- Lua code written for compiled schemas, and what that code calls (ADR-295).
--
-- `schema` plans each schema: the checks its keywords make, in the order they run, with the
-- numbers of the functions of its subschemas. This module writes one Lua function per plan, with
-- the keywords' checks in line and the schema's constants in place, and loads the functions
-- planned since the last write together, in chunks (one document's schemas, as a rule). A function
-- reports the errors itself: the same records, in the same order, as the closures it replaces did
-- (`fail`, `prefix`, `take` and the rest below are theirs).
--
-- Where that order allows, the code is the fast kind JSON Schema code generators write:
--   * a subschema with no subschemas of its own below the value (`type`, `enum`, `format`,
--     `minimum`, a `$ref` to such a schema, ...) is checked by an expression in place
--     (`Batch:leaf`); its function runs only when the expression says no, to report why;
--   * an object's declared properties are looked up by name, in a fixed order, instead of a loop
--     over every member; when one fails, `object_props` takes over and goes on in the order of the
--     loop the errors were always reported in, reusing what was checked already, so no value is
--     checked twice. A schema below that could stop the whole validation (a reference back to
--     itself without going down into the value, or a dynamic reference) keeps the loop;
--   * a validator that stops at the first failure gets functions that return at it, without
--     recording what an error list would need (`first_only`).
--
-- No text of the document becomes code: strings are quoted with only printable ASCII left as it
-- is, longer ones and every other constant (patterns' matchers, format checkers, tables) are passed
-- in a table, and the chunk runs in an empty environment. The code has bounds: past a number of
-- properties, names or subschemas a function loops over a table instead of writing each one out,
-- expressions written in place of calls have a length, a depth and a total per function, and a
-- chunk has a size. LuaJIT loads a chunk's bytecode without its debug information, which would take
-- a third of its memory.
--
-- Nothing here makes a closure per compile or per chunk: LuaJIT keeps a closure that only a few
-- traces saw as a constant of those traces, and with it every schema it reaches. A function the
-- code defines is made three times for that reason (`Batch:func`, `Batch:quick`).
local value = require("apigenie.openapi.value")
local pointer = require("apigenie.openapi.pointer")

local json_type, equal, utf8_length = value.json_type, value.equal, value.utf8_length
local null = value.null
local type, pairs, next, rawequal, setmetatable, tostring, error =
  type, pairs, next, rawequal, setmetatable, tostring, error
local floor, fmod, huge = math.floor, math.fmod, math.huge
local format, find, concat = string.format, string.find, table.concat

local M = {}

local MAX_DEPTH = "x-apigenie-max-depth"

-- Errors -----------------------------------------------------------------------------------

-- Error records keep their instance path reversed: the keyword that sees a failing property or
-- item appends its key while returning, so passing values never build a path.
-- Inside a check whose errors would be thrown away (`not`, `if`, the first pass over anyOf and
-- oneOf), `ctx.quiet` is above 0 and a failure records nothing.
local function fail(ctx, location, keyword, message)
  if ctx.quiet > 0 then
    return false
  end
  local errors = ctx.errors
  errors[#errors + 1] = { location = location, keyword = keyword, message = message }
  return false
end
M.fail = fail

-- `type`'s failure, whose message is built only when it is recorded.
local function fail_type(ctx, location, expected, t)
  if ctx.quiet > 0 then
    return false
  end
  return fail(ctx, location, "type", "expected type " .. expected .. ", found " .. (t or "unknown"))
end

-- Runs fn(inst, ctx, ann) for its verdict alone: no error is recorded and the first failure ends it.
local function verdict(fn, inst, ctx, ann)
  local all = ctx.all
  ctx.quiet = ctx.quiet + 1
  ctx.all = false
  local ok = fn(inst, ctx, ann)
  ctx.quiet = ctx.quiet - 1
  ctx.all = all
  return ok
end

local function prefix(ctx, mark, key)
  local errors = ctx.errors
  for i = mark + 1, #errors do
    local e = errors[i]
    local path = e.path
    if path then
      path[#path + 1] = key
    else
      e.path = { key }
    end
  end
end

-- Moves the errors after `mark` out of the list and returns them.
local function take(ctx, mark)
  local errors = ctx.errors
  local n = #errors
  if n == mark then
    return nil
  end
  local taken = {}
  for i = mark + 1, n do
    taken[#taken + 1] = errors[i]
    errors[i] = nil
  end
  return taken
end

local function render(errors, base)
  local out = {}
  for i, e in ipairs(errors) do
    local path = base or ""
    local reversed = e.path
    if reversed then
      for j = #reversed, 1, -1 do
        local token = reversed[j]
        if type(token) ~= "string" or find(token, "[~/]") then
          token = pointer.escape(token)
        end
        path = path .. "/" .. token
      end
    end
    out[i] = {
      instance_path = path,
      schema_path = e.location,
      keyword = e.keyword,
      message = e.message,
      causes = e.causes and render(e.causes, path) or nil,
    }
  end
  return out
end
M.render = render

-- Annotations ------------------------------------------------------------------------------

local function new_ann()
  return { props = {}, items = 0 }
end

local function merge(src, dst)
  for k in pairs(src.props) do
    dst.props[k] = true
  end
  if src.all_props then
    dst.all_props = true
  end
  if src.items > dst.items then
    dst.items = src.items
  end
  if src.all_items then
    dst.all_items = true
  end
  if src.contains then
    dst.contains = dst.contains or {}
    for i in pairs(src.contains) do
      dst.contains[i] = true
    end
  end
end

-- Dynamic scope ----------------------------------------------------------------------------

local function enter(ctx, resource)
  local scope = ctx.scope
  if resource ~= nil and scope[#scope] ~= resource then
    scope[#scope + 1] = resource
    return true
  end
  return false
end

local function leave(ctx, pushed)
  if pushed then
    local scope = ctx.scope
    scope[#scope] = nil
  end
end

-- Infinite recursion ------------------------------------------------------------------------

-- A reference that leads back to its own evaluation of the same instance never ends: `Pet` with
-- `oneOf: [Cat]` where `Cat` is `allOf: [Pet]`, for instance. Each reference keeps the instances it
-- is evaluating; meeting one again aborts the whole validation, as jv_schema does, rather than
-- report a verdict the schema doesn't define.
local RECURSION = {}
M.RECURSION = RECURSION

local function guard(ctx, fn, inst, loc)
  local active = ctx.active
  local list = active[fn]
  if not list then
    list = {}
    active[fn] = list
  end
  for i = 1, #list do
    if rawequal(list[i], inst) then
      error({ [RECURSION] = true, location = loc }, 0)
    end
  end
  list[#list + 1] = inst
end

local function unguard(ctx, fn)
  local list = ctx.active[fn]
  list[#list] = nil
end

-- API Genie's extension `x-apigenie-max-depth` --------------------------------------------

-- Whether `inst`, a table, nests more than `levels` levels of arrays and objects: `[]` nests none,
-- `[1]` and `{"a": {}}` one. `proven` holds, for the values already measured in this validation,
-- a number of levels each is known not to nest deeper than, so that nested limits (a recursive
-- schema with a limit at each level) measure each value once.
local function nests_deeper(inst, levels, proven)
  local known = proven[inst]
  if known and known <= levels then
    return false
  end
  if next(inst) == nil then
    proven[inst] = 0
    return false
  end
  if levels == 0 then
    return true
  end
  for _, v in pairs(inst) do
    if type(v) == "table" and v ~= null and nests_deeper(v, levels - 1, proven) then
      return true
    end
  end
  proven[inst] = levels
  return false
end

local WEAK_KEYS = { __mode = "k" }

local function deeper(inst, ctx, levels)
  local proven = ctx.proven
  if not proven then
    proven = setmetatable({}, WEAK_KEYS)
    ctx.proven = proven
  end
  return nests_deeper(inst, levels, proven)
end

-- Checks the generated code calls --------------------------------------------------------------

local function is_multiple(inst, multiple)
  local q = inst / multiple
  if q == q and q ~= huge and q ~= -huge then
    local r = q - floor(q)
    -- decimal multiples such as 0.0075 / 0.0001 land a hair off an integer
    if r < 1e-9 or r > 1 - 1e-9 then
      return true
    end
  elseif inst == inst and inst ~= huge and inst ~= -huge and fmod(inst, multiple) == 0 then
    -- the quotient overflowed, but the remainder is exact
    return true
  end
  return false
end

local function unique_items(inst)
  local seen = {}
  local n = #inst
  for i = 1, n do
    local v = inst[i]
    local vt = json_type(v)
    if vt == "object" or vt == "array" then
      for j = i + 1, n do
        if equal(v, inst[j]) then
          return false
        end
      end
    else
      -- one table per type: 1 and true must not collide
      local bucket = seen[vt]
      if not bucket then
        bucket = {}
        seen[vt] = bucket
      end
      if bucket[v] then
        return false
      end
      bucket[v] = true
    end
  end
  return true
end

local function count_members(inst)
  local count = 0
  for _ in pairs(inst) do
    count = count + 1
  end
  return count
end

local function enum_has(scalars, tables, inst)
  local t = json_type(inst)
  if t ~= "object" and t ~= "array" then
    return scalars[inst] == true
  end
  for i = 1, #tables do
    if equal(inst, tables[i]) then
      return true
    end
  end
  return false
end

-- `required`, once the code found a name missing (or for more names than it writes out).
local function check_required(inst, ctx, names, where)
  local ok = true
  for i = 1, #names do
    if inst[names[i]] == nil then
      if ctx.quiet > 0 then
        return false
      end
      ok = fail(ctx, where, "required", "required property '" .. names[i] .. "' is missing")
      if not ctx.all then
        return false
      end
    end
  end
  return ok
end

-- The position of each declared property in `D.names`, made when first needed.
local function positions(D)
  local pos = {}
  local names = D.names
  for i = 1, #names do
    pos[names[i]] = i
  end
  D.pos = pos
  return pos
end

-- `properties`, `patternProperties` and `additionalProperties` in one pass over the members, in
-- the order `pairs` gives them, which is the order their errors are reported in. `fp` and `se`
-- carry on from the code that looked the declared properties up by name, in their order (`names`):
-- those before position `fp` passed, the one at `fp` failed with the errors `se` (nil: check it
-- again; a schema without subschemas costs little), and those after it weren't checked. With `fp`
-- 0 nothing was checked yet.
local function object_props(inst, ctx, ann, F, D, fp, se)
  local pos = D.pos or positions(D)
  local list, patterns, additional = D.list, D.patterns, D.additional
  local npat = patterns and #patterns or 0
  local ok = true
  local all = ctx.all
  for k, v in pairs(inst) do
    local matched = false
    local p = pos[k]
    if p then
      matched = true
      if p < fp then
        if ann then
          ann.props[k] = true
        end
      else
        local mark = #ctx.errors
        local passed
        if p == fp and se then
          local errors = ctx.errors
          for i = 1, #se do
            errors[mark + i] = se[i]
          end
          passed = false
        else
          passed = F[list[p]](v, ctx, nil)
        end
        if passed then
          if ann then
            ann.props[k] = true
          end
        else
          prefix(ctx, mark, k)
          ok = false
          if not all then
            return false
          end
        end
      end
    end
    for i = 1, npat do
      local pat = patterns[i]
      local found, match_err = pat.match(k)
      if not found and match_err then
        -- a name the pattern couldn't be run on fails, rather than passing unchecked
        matched = true
        local mark = #ctx.errors
        fail(ctx, D.where_patterns, "patternProperties", "property name is too costly to match against pattern")
        prefix(ctx, mark, k)
        ok = false
        if not all then
          return false
        end
      elseif found then
        matched = true
        local mark = #ctx.errors
        if F[pat.index](v, ctx, nil) then
          if ann then
            ann.props[k] = true
          end
        else
          prefix(ctx, mark, k)
          ok = false
          if not all then
            return false
          end
        end
      end
    end
    if not matched and additional then
      local mark = #ctx.errors
      if F[additional](v, ctx, nil) then
        if ann then
          ann.props[k] = true
        end
      else
        if D.additional_false then
          -- name the property at the object, not as a false schema below it
          take(ctx, mark)
          fail(ctx, D.where_additional, "additionalProperties", "property '" .. k .. "' is not allowed")
        else
          prefix(ctx, mark, k)
        end
        ok = false
        if not all then
          return false
        end
      end
    end
  end
  return ok
end

-- The annotations of an object whose properties all passed the code that looks them up by name.
local function mark_props(inst, ann, D)
  local props = ann.props
  if D.mark_all then
    for k in pairs(inst) do
      props[k] = true
    end
    return
  end
  local names = D.names
  for i = 1, #names do
    local k = names[i]
    if inst[k] ~= nil then
      props[k] = true
    end
  end
end

-- `anyOf` once no branch passed: the branches again, for their errors.
local function any_of_failed(D, inst, ctx)
  if ctx.quiet > 0 then
    return false
  end
  local F, fns = D.F, D.fns
  local mark = #ctx.errors
  for i = 1, #fns do
    F[fns[i]](inst, ctx, nil)
  end
  local causes = take(ctx, mark)
  fail(ctx, D.where, "anyOf", "value does not match any anyOf subschema")
  ctx.errors[#ctx.errors].causes = causes
  return false
end

local function any_of(D, inst, ctx, ann)
  local F, fns = D.F, D.fns
  local ok = false
  for i = 1, #fns do
    local branch = ann and new_ann() or nil
    if verdict(F[fns[i]], inst, ctx, branch) then
      ok = true
      if branch then
        merge(branch, ann)
      else
        break
      end
    end
  end
  if ok then
    return true
  end
  return any_of_failed(D, inst, ctx)
end

local function one_of(D, inst, ctx, ann)
  local F, fns = D.F, D.fns
  local n = #fns
  local passed, passed_ann = 0, nil
  for i = 1, n do
    local branch = ann and new_ann() or nil
    if verdict(F[fns[i]], inst, ctx, branch) then
      passed = passed + 1
      passed_ann = branch
      if passed > 1 then
        break
      end
    end
  end
  local causes
  if passed == 0 and ctx.quiet == 0 then
    -- no branch passes: run them again for their errors
    local mark = #ctx.errors
    for i = 1, n do
      F[fns[i]](inst, ctx, nil)
    end
    causes = take(ctx, mark)
  end
  if passed == 1 then
    if passed_ann then
      merge(passed_ann, ann)
    end
    return true
  end
  if ctx.quiet > 0 then
    return false
  end
  if passed == 0 then
    fail(ctx, D.where, "oneOf", "value does not match any oneOf subschema")
    ctx.errors[#ctx.errors].causes = causes
  else
    fail(ctx, D.where, "oneOf", "value matches more than one oneOf subschema")
  end
  return false
end

local function contains(D, inst, ctx, ann)
  local F = D.F
  local fn = F[D.index]
  local count = 0
  local matched = ann and D.evaluates and {} or nil
  for i = 1, #inst do
    if verdict(fn, inst[i], ctx, nil) then
      count = count + 1
      if matched then
        matched[i] = true
      end
    end
  end
  local min_c, max_c = D.min, D.max
  if count < min_c then
    if D.default_min then
      return fail(ctx, D.where, "contains", "array does not contain a matching item")
    end
    return fail(ctx, D.where_min, "minContains", "array contains too few matching items")
  end
  if max_c and count > max_c then
    return fail(ctx, D.where_max, "maxContains", "array contains too many matching items")
  end
  if matched and next(matched) then
    ann.contains = ann.contains or {}
    for i in pairs(matched) do
      ann.contains[i] = true
    end
  end
  return true
end

local function property_names(D, inst, ctx)
  local fn = D.F[D.index]
  for k in pairs(inst) do
    local mark = #ctx.errors
    if not fn(k, ctx, nil) then
      prefix(ctx, mark, k)
      return false
    end
  end
  return true
end

-- `dependencies` (draft 4 to 7), `dependentRequired` and `dependentSchemas` (2019-09 and later).
local function dependencies(D, inst, ctx, ann)
  local ok = true
  local required = D.required
  for i = 1, #required do
    local d = required[i]
    if inst[d.name] ~= nil then
      local names = d.names
      for j = 1, #names do
        local n = names[j]
        if inst[n] == nil then
          ok = fail(ctx, d.where, d.kw, "dependent property '" .. n .. "' is missing")
          if not ctx.all then
            return false
          end
        end
      end
    end
  end
  local F, schemas = D.F, D.schemas
  for i = 1, #schemas do
    local d = schemas[i]
    if inst[d.name] ~= nil and not F[d.index](inst, ctx, ann) then
      ok = false
      if not ctx.all then
        return false
      end
    end
  end
  return ok
end

local function dynamic_ref(slot, inst, ctx, ann)
  local F = slot.F
  local fn, resource = F[slot.index], slot.resource
  local name = slot.name
  if name then
    local scope, dynamic, compiled = ctx.scope, slot.dynamic, slot.compiled
    for i = 1, #scope do
      local anchors = dynamic[scope[i]]
      local found = anchors and anchors[name]
      if found then
        fn, resource = F[compiled[found]], scope[i]
        break
      end
    end
  end
  local depth = ctx.depth + 1
  if depth > slot.max_depth then
    return fail(ctx, slot.where, slot.keyword, slot.message)
  end
  guard(ctx, fn, inst, slot.where)
  ctx.depth = depth
  local pushed = enter(ctx, resource)
  local ok = fn(inst, ctx, ann)
  leave(ctx, pushed)
  ctx.depth = depth - 1
  unguard(ctx, fn)
  return ok
end

local function recursive_ref(slot, inst, ctx, ann)
  local F = slot.F
  local fn, resource = F[slot.index], slot.resource
  if slot.recursive then
    local scope, roots, compiled = ctx.scope, slot.roots, slot.compiled
    for i = #scope, 1, -1 do
      local root = roots[scope[i]]
      if not root then
        break
      end
      fn, resource = F[compiled[root]], scope[i]
    end
  end
  local depth = ctx.depth + 1
  if depth > slot.max_depth then
    return fail(ctx, slot.where, slot.keyword, slot.message)
  end
  guard(ctx, fn, inst, slot.where)
  ctx.depth = depth
  local pushed = enter(ctx, resource)
  local ok = fn(inst, ctx, ann)
  leave(ctx, pushed)
  ctx.depth = depth - 1
  unguard(ctx, fn)
  return ok
end

local function always()
  return true
end

-- What a chunk's code reads: its locals are made from these, by name, in the chunk's first line.
local RUNTIME = {
  json_type = json_type, null = null, equal = equal, utf8_length = utf8_length, type = type, pairs = pairs,
  floor = floor, huge = huge, fail = fail, fail_type = fail_type, verdict = verdict, prefix = prefix, take = take,
  new_ann = new_ann, merge = merge, enter = enter, leave = leave, guard = guard, unguard = unguard,
  deeper = deeper, is_multiple = is_multiple, unique_items = unique_items, count_members = count_members,
  enum_has = enum_has, check_required = check_required, object_props = object_props, mark_props = mark_props,
  any_of = any_of, any_of_failed = any_of_failed, one_of = one_of, contains = contains, property_names = property_names,
  dependencies = dependencies, dynamic_ref = dynamic_ref, recursive_ref = recursive_ref, always = always,
  EMPTY = {},
}
local HEADER
do
  local names = {}
  for name in pairs(RUNTIME) do
    names[#names + 1] = name
  end
  table.sort(names)
  local fields = {}
  for i, name in ipairs(names) do
    fields[i] = "R." .. name
  end
  HEADER = "local F, Q, K, R = ...\nlocal " .. concat(names, ", ") .. " = " .. concat(fields, ", ") .. "\n"
end

-- Writing code -------------------------------------------------------------------------------

-- Limits on what one function writes out; past them it loops over a table.
local MAX_PROPERTIES = 64 -- declared properties looked up by name
local MAX_NAMES = 32 -- `required` names checked in line
local MAX_LIST = 64 -- subschemas of `allOf`, `prefixItems`
local MAX_LITERAL = 200 -- bytes of a string written as a literal
local MAX_LEAF = 600 -- characters of an expression written in place of a call
local MAX_NESTING = 12 -- subschemas in subschemas one expression goes down through
local MAX_INLINE = 8192 -- characters of expressions one function writes in place of calls
local MAX_CHUNK = 512 * 1024 -- characters of code loaded at once

-- A Lua string literal of `s` that holds no byte but printable ASCII: every other byte, `"` and `\`
-- are written as decimal escapes, so nothing in `s` can end the literal or reach the code.
local UNSAFE = '[%z\1-\31"\\\127-\255]'
local ESCAPES = {}
for byte = 0, 255 do
  ESCAPES[string.char(byte)] = format("\\%03d", byte)
end

local function quote(s)
  if not find(s, UNSAFE) then
    return '"' .. s .. '"'
  end
  return '"' .. s:gsub(UNSAFE, ESCAPES) .. '"'
end
M.quote = quote

local function number_literal(n)
  if type(n) ~= "number" or n ~= n or n == huge or n == -huge then
    return nil
  end
  local s = format("%.17g", n)
  if tonumber(s) ~= n then
    return nil
  end
  if n < 0 or (n == 0 and 1 / n < 0) then
    s = "(" .. s .. ")"
  end
  return s
end

-- The code of the functions of one compile: `code` is the compiler's (or pool's), `K` the
-- constants this chunk's code reads.
local Batch = {}
Batch.__index = Batch
-- The writers of the checks, by kind: `KW[kind](batch, item)`.
local KW = {}

-- The constant `v` in the chunk's table of constants, each kept once (NaN, which can't be a key,
-- once per use).
function Batch:k(v)
  local K = self.K
  if v ~= v then
    K[#K + 1] = v
    return "K[" .. #K .. "]"
  end
  local index = self.kindex[v]
  if not index then
    index = #K + 1
    K[index] = v
    self.kindex[v] = index
  end
  return "K[" .. index .. "]"
end

function Batch:str(s)
  if #s <= MAX_LITERAL then
    return quote(s)
  end
  return self:k(s)
end

function Batch:num(n)
  return number_literal(n) or self:k(n)
end

-- A location for `fail`: nil where schemas are shared.
function Batch:loc(where)
  if where == nil then
    return "nil"
  end
  return self:str(where)
end

-- A constant written as a literal when it is a scalar that has one, so that `==` compares it.
function Batch:scalar(v)
  local t = type(v)
  if t == "string" then
    return self:str(v)
  elseif t == "number" then
    return self:num(v)
  elseif t == "boolean" then
    return v and "true" or "false"
  elseif rawequal(v, null) then
    return "null"
  end
  return self:k(v)
end

function Batch:emit(s)
  local out = self.out
  out[#out + 1] = s
end

function Batch:name(prefix_)
  self.names = self.names + 1
  return prefix_ .. self.names
end

-- The statements after a failed check: stop at the first failure, or run `more` (by default: the
-- schema failed) and go on to the next check. Code for a validator that stops at the first failure
-- only (`code.first_only`) just stops.
function Batch:failed(more)
  if self.first_only then
    return self.ret
  end
  return "if not ctx.all then " .. self.ret .. " end " .. (more or "ok = false")
end

function Batch:on_fail()
  self:emit(self:failed())
end

-- Leaf expressions ---------------------------------------------------------------------------

-- The checks an expression can make: each needs nothing but the value.
local LEAF = { type = true, enum = true, const = true, minimum = true, maximum = true, multipleOf = true,
  minLength = true, maxLength = true, pattern = true, format = true, minItems = true, maxItems = true,
  uniqueItems = true, allOf = true, anyOf = true, ["not"] = true }

-- The JSON type a check applies to.
local APPLIES = { minimum = "number", maximum = "number", multipleOf = "number", minLength = "string",
  maxLength = "string", pattern = "string", minItems = "array", maxItems = "array", uniqueItems = "array" }

local function type_test(name, x)
  if name == "integer" then
    return format("(type(%s) == \"number\" and floor(%s) == %s and %s ~= huge and %s ~= -huge)", x, x, x, x, x)
  elseif name == "null" then
    return x .. " == null"
  elseif name == "object" or name == "array" then
    return format("json_type(%s) == %q", x, name)
  end
  return format("type(%s) == %q", x, name)
end

local function applies_test(kind, x)
  local applies = APPLIES[kind]
  if applies == "array" then
    return format("json_type(%s) ~= \"array\"", x)
  end
  return format("type(%s) ~= %q", x, applies)
end

-- An expression that is true exactly when the value in the variable `x` passes the schema
-- `index`, `steps` references away from the function the expression is written into: nil when
-- the schema checks something below the value, or the expression would be too long. It reads
-- nothing but `x` and `ctx.depth`, records no error, and raises none.
function Batch:leaf(index, x, steps, seen, level)
  level = level or 0
  if level > MAX_NESTING then
    return nil
  end
  local code = self.code
  if code.not_leaf[index] then
    return nil
  end
  local plan = code.plans[index]
  if plan.kind == "always" then
    return "true"
  elseif plan.kind == "false" then
    return "false"
  end
  if plan.depth or plan.unevaluated then
    code.not_leaf[index] = true
    return nil
  end
  seen = seen or {}
  if seen[index] then
    return nil
  end
  seen[index] = true
  local parts = {}
  local known -- the type `x` has once the parts so far hold
  local ref = plan.ref
  if ref then
    local target = self:leaf(ref.target, x, steps + 1, seen, level + 1)
    if not target then
      seen[index] = nil
      return nil
    end
    parts[#parts + 1] = format("(ctx.depth <= %s and %s)", self:num(self.max_depth - steps - 1), target)
  end
  for _, item in ipairs(plan.checks) do
    local kind = item.kind
    if not LEAF[kind] then
      code.not_leaf[index] = true
      seen[index] = nil
      return nil
    end
    local e = self:leaf_check(item, x, known, steps, seen, level)
    if not e then
      seen[index] = nil
      return nil
    end
    parts[#parts + 1] = e
    if kind == "type" and #item.names == 1 then
      known = item.names[1] == "integer" and "number" or item.names[1]
    end
  end
  seen[index] = nil
  if #parts == 0 then
    return "true"
  end
  local e = "(" .. concat(parts, " and ") .. ")"
  if #e > MAX_LEAF then
    return nil
  end
  return e
end

function Batch:leaf_check(item, x, known, steps, seen, level)
  local kind = item.kind
  local applies = APPLIES[kind]
  local e
  if kind == "type" then
    local tests = {}
    for i, name in ipairs(item.names) do
      tests[i] = type_test(name, x)
    end
    return "(" .. concat(tests, " or ") .. ")"
  elseif kind == "enum" then
    if #item.tables > 0 then
      return format("enum_has(%s, %s, %s)", self:k(item.scalars), self:k(item.tables), x)
    end
    if item.inline then
      local tests = {}
      for i, v in ipairs(item.inline) do
        tests[i] = x .. " == " .. self:scalar(v)
      end
      return "(" .. concat(tests, " or ") .. ")"
    end
    return format("%s[%s] == true", self:k(item.scalars), x)
  elseif kind == "const" then
    if item.scalar then
      return "(" .. x .. " == " .. self:scalar(item.value) .. ")"
    end
    return format("equal(%s, %s)", x, self:k(item.value))
  elseif kind == "minimum" or kind == "maximum" then
    local op = kind == "minimum" and (item.exclusive and ">" or ">=") or (item.exclusive and "<" or "<=")
    e = format("%s %s %s", x, op, self:num(item.value))
  elseif kind == "multipleOf" then
    e = format("is_multiple(%s, %s)", x, self:num(item.value))
  elseif kind == "minLength" then
    local n = self:num(item.value)
    e = format("#%s >= %s and utf8_length(%s) >= %s", x, n, x, n)
  elseif kind == "maxLength" then
    local n = self:num(item.value)
    e = format("(#%s <= %s or utf8_length(%s) <= %s)", x, n, x, n)
  elseif kind == "pattern" then
    e = format("%s(%s)", self:k(item.match), x)
  elseif kind == "format" then
    local t = known and format("%q", known) or format("json_type(%s)", x)
    return format("%s(%s, %s)", self:k(item.check), x, t)
  elseif kind == "minItems" then
    e = format("#%s >= %s", x, self:num(item.value))
  elseif kind == "maxItems" then
    e = format("#%s <= %s", x, self:num(item.value))
  elseif kind == "uniqueItems" then
    e = format("unique_items(%s)", x)
  elseif kind == "allOf" or kind == "anyOf" then
    local parts = {}
    for i, child in ipairs(item.children) do
      local c = self:leaf(child, x, steps, seen, level + 1)
      if not c then
        return nil
      end
      parts[i] = c
    end
    if #parts == 0 then
      return kind == "allOf" and "true" or "false"
    end
    return "(" .. concat(parts, kind == "allOf" and " and " or " or ") .. ")"
  elseif kind == "not" then
    local c = self:leaf(item.child, x, steps, seen, level + 1)
    return c and "not " .. c or nil
  end
  if known == applies then
    return "(" .. e .. ")"
  end
  return format("(%s or %s)", applies_test(kind, x), e)
end

-- Whether a subschema's function always passes, so a check needn't call it.
function Batch:trivial(index)
  return self.code.plans[index].kind == "always"
end

-- The expression of the schema `index` for the value in `x`, to write in place of a call to its
-- function while the function being written has room for it (`MAX_INLINE`); nil to call it.
function Batch:inline(index, x)
  local memo = self.memo[x]
  if not memo then
    memo = {}
    self.memo[x] = memo
  end
  local e = memo[index]
  if e == nil then
    e = self:leaf(index, x, 0) or false
    memo[index] = e
  end
  if e and #e <= self.room then
    self.room = self.room - #e
    return e
  end
  return nil
end

-- Writing a function -----------------------------------------------------------------------

-- The kinds of checks that read `t`, the value's JSON type.
local READS_T = { type = true, enum = false, minimum = true, maximum = true, multipleOf = true, minLength = true,
  maxLength = true, pattern = true, format = true, content = true, minItems = true, maxItems = true,
  uniqueItems = true, items = true, contains = true, required = true, propertyCount = true, properties = true,
  propertyNames = true, dependencies = true, unevaluatedItems = true, unevaluatedProperties = true }

-- The code of function `index`. The loop makes the function three times, keeping the last: LuaJIT
-- takes a closure made fewer times than that as a constant of the traces that run it, and those
-- traces would keep this chunk, its constants and its schemas alive after the spec is dropped.
function Batch:func(index)
  local code = self.code
  local plan = code.plans[index]
  self.out, self.names, self.room = {}, 0, MAX_INLINE
  local head = format("for _ = 1, 3 do F[%d] = function(inst, ctx, ann)", index)
  if plan.kind == "always" then
    return head .. " return true end end"
  elseif plan.kind == "false" then
    return head .. format(" return fail(ctx, %s, \"false\", \"value is rejected by a false schema\") end end",
      self:loc(plan.where))
  end
  self:emit(head)
  local d = plan.depth
  if d then
    self:emit(format("if type(inst) == \"table\" and inst ~= null and deeper(inst, ctx, %s) then return fail(ctx, %s, %q, %s) end",
      self:num(d.levels), self:loc(d.where), MAX_DEPTH, self:str(d.message)))
  end
  local needs_t = false
  for _, item in ipairs(plan.checks) do
    if READS_T[item.kind] then
      needs_t = true
    end
  end
  if needs_t then
    self:emit("local t = json_type(inst)")
  end
  if plan.resource then
    self:emit("local pushed = enter(ctx, " .. self:str(plan.resource) .. ")")
    self.ret = "leave(ctx, pushed) return false"
  else
    self.ret = "return false"
  end
  if plan.unevaluated then
    self:emit("local own = new_ann()")
    self.A = "own"
  else
    self.A = "ann"
  end
  self:emit("local ok = true")
  if plan.ref then
    self:reference(plan.ref)
  end
  for _, item in ipairs(plan.checks) do
    KW[item.kind](self, item)
  end
  if plan.unevaluated then
    self:emit("if ok and ann then merge(own, ann) end")
  end
  if plan.resource then
    self:emit("leave(ctx, pushed)")
  end
  self:emit("return ok end end")
  return concat(self.out, " ")
end

-- `$ref`: the target, with the dynamic scope moved into its resource, counted against the depth
-- references may nest to and guarded against coming back to the same value.
function Batch:reference(ref)
  local A = self.A
  if ref.target == nil then
    error("a reference was left unresolved")
  end
  local f, dv, r, p = self:name("f"), self:name("d"), self:name("r"), self:name("p")
  self:emit(format("do local %s = ctx.depth + 1 if %s > %s then fail(ctx, %s, %q, %s)", dv, dv,
    self:num(self.max_depth), self:loc(ref.where), ref.keyword, self:str(ref.message)))
  self:on_fail()
  self:emit(format("else local %s = F[%d] guard(ctx, %s, inst, %s) ctx.depth = %s", f, ref.target, f,
    self:loc(ref.where), dv))
  if ref.resource then
    self:emit(format("local %s = enter(ctx, %s)", p, self:str(ref.resource)))
  end
  self:emit(format("local %s = %s(inst, ctx, %s)", r, f, A))
  if ref.resource then
    self:emit(format("leave(ctx, %s)", p))
  end
  self:emit(format("ctx.depth = %s - 1 unguard(ctx, %s) if not %s then", dv, f, r))
  self:on_fail()
  self:emit("end end end")
end

KW["dynamicRef"] = function(self, item)
  self:emit(format("if not dynamic_ref(%s, inst, ctx, %s) then", self:k(item.slot), self.A))
  self:on_fail()
  self:emit("end")
end

KW["recursiveRef"] = function(self, item)
  self:emit(format("if not recursive_ref(%s, inst, ctx, %s) then", self:k(item.slot), self.A))
  self:on_fail()
  self:emit("end")
end

KW["type"] = function(self, item)
  local tests = {}
  for i, name in ipairs(item.names) do
    if name == "integer" then
      tests[i] = "(t == \"number\" and floor(inst) == inst and inst ~= huge and inst ~= -huge)"
    else
      tests[i] = format("t == %q", name)
    end
  end
  self:emit(format("if not (%s) then fail_type(ctx, %s, %s, t)", concat(tests, " or "), self:loc(item.where),
    self:str(item.expected)))
  self:on_fail()
  self:emit("end")
end

-- A check whose failure is one error: `test` is true when the value passes.
function Batch:simple(test, item, keyword, message)
  self:emit(format("if not (%s) then fail(ctx, %s, %q, %s)", test, self:loc(item.where), keyword, message))
  self:on_fail()
  self:emit("end")
end

KW["enum"] = function(self, item)
  local test
  if #item.tables > 0 then
    test = format("enum_has(%s, %s, inst)", self:k(item.scalars), self:k(item.tables))
  elseif item.inline then
    local tests = {}
    for i, v in ipairs(item.inline) do
      tests[i] = "inst == " .. self:scalar(v)
    end
    test = concat(tests, " or ")
  else
    test = format("%s[inst] == true", self:k(item.scalars))
  end
  self:simple(test, item, "enum", "\"value is not in enum\"")
end

KW["const"] = function(self, item)
  local test
  if item.scalar then
    test = "inst == " .. self:scalar(item.value)
  else
    test = format("equal(inst, %s)", self:k(item.value))
  end
  self:simple(test, item, "const", "\"value does not equal const\"")
end

KW["minimum"] = function(self, item)
  local op = item.exclusive and ">" or ">="
  self:simple(format("t ~= \"number\" or inst %s %s", op, self:num(item.value)), item,
    item.exclusive and "exclusiveMinimum" or "minimum",
    item.exclusive and "\"number is not greater than exclusive minimum\"" or "\"number is less than minimum\"")
end

KW["maximum"] = function(self, item)
  local op = item.exclusive and "<" or "<="
  self:simple(format("t ~= \"number\" or inst %s %s", op, self:num(item.value)), item,
    item.exclusive and "exclusiveMaximum" or "maximum",
    item.exclusive and "\"number is not less than exclusive maximum\"" or "\"number is greater than maximum\"")
end

KW["multipleOf"] = function(self, item)
  self:simple(format("t ~= \"number\" or is_multiple(inst, %s)", self:num(item.value)), item, "multipleOf",
    "\"number is not a multiple of the required value\"")
end

KW["minLength"] = function(self, item)
  local n = self:num(item.value)
  self:simple(format("t ~= \"string\" or #inst >= %s and utf8_length(inst) >= %s", n, n), item, "minLength",
    "\"string is shorter than minLength\"")
end

KW["maxLength"] = function(self, item)
  local n = self:num(item.value)
  self:simple(format("t ~= \"string\" or #inst <= %s or utf8_length(inst) <= %s", n, n), item, "maxLength",
    "\"string is longer than maxLength\"")
end

KW["pattern"] = function(self, item)
  local found, err = self:name("m"), self:name("e")
  self:emit(format("if t == \"string\" then local %s, %s = %s(inst) if not %s then fail(ctx, %s, \"pattern\", %s and "
    .. "\"string is too costly to match against pattern\" or \"string does not match pattern\")", found, err,
    self:k(item.match), found, self:loc(item.where), err))
  self:on_fail()
  self:emit("end end")
end

KW["format"] = function(self, item)
  self:simple(format("%s(inst, t)", self:k(item.check)), item, "format",
    "t == \"string\" and \"string does not match the required format\" or \"value does not match the required format\"")
end

KW["content"] = function(self, item)
  self:emit(format("if not %s(inst, t, ctx) then", self:k(item.check)))
  self:on_fail()
  self:emit("end")
end

KW["minItems"] = function(self, item)
  self:simple(format("t ~= \"array\" or #inst >= %s", self:num(item.value)), item, "minItems",
    "\"array has too few items\"")
end

KW["maxItems"] = function(self, item)
  self:simple(format("t ~= \"array\" or #inst <= %s", self:num(item.value)), item, "maxItems",
    "\"array has too many items\"")
end

KW["uniqueItems"] = function(self, item)
  self:simple("t ~= \"array\" or unique_items(inst)", item, "uniqueItems", "\"array items are not unique\"")
end

-- Statements that check the value in `v` against the subschema `index`; when it fails they prefix
-- its errors with `key` and run the statements `failed`. `m` is a variable that holds the number
-- of errors before the check (valid values add none), which `failed` brings up to date when the
-- check goes on.
function Batch:check_child(index, v, key, m, failed)
  if self:trivial(index) then
    return
  end
  local e = self:inline(index, v)
  if e then
    self:emit(format("if not %s then %s = #ctx.errors if not F[%d](%s, ctx, nil) then prefix(ctx, %s, %s)",
      e, m, index, v, m, key))
    self:emit(failed)
    self:emit("end end")
  else
    self:emit(format("if not F[%d](%s, ctx, nil) then prefix(ctx, %s, %s)", index, v, m, key))
    self:emit(failed)
    self:emit("end")
  end
end

KW["items"] = function(self, item)
  local A = self.A
  -- `v`, as in `properties`, so that a subschema's expression for it is written once (`inline`)
  local c, n, m, v = self:name("c"), self:name("n"), self:name("m"), "v"
  local failed = self:failed(format("%s = false %s = #ctx.errors", c, m))
  self:emit(format("if t == \"array\" then local %s, %s, %s = true, #inst, #ctx.errors", c, n, m))
  local prefix_list, np = item.prefix, #item.prefix
  if np > 0 then
    if np <= MAX_LIST then
      for i, child in ipairs(prefix_list) do
        if not self:trivial(child) then
          self:emit(format("if %s >= %d then local %s = inst[%d]", n, i, v, i))
          self:check_child(child, v, tostring(i - 1), m, failed)
          self:emit("end")
        end
      end
    else
      local i = self:name("i")
      self:emit(format("local P = %s for %s = 1, (%d < %s and %d or %s) do local %s = inst[%s] if not F[P[%s]](%s, ctx, nil) then "
        .. "prefix(ctx, %s, %s - 1)", self:k(prefix_list), i, np, n, np, n, v, i, i, v, m, i))
      self:emit(failed)
      self:emit("end end")
    end
  end
  if item.rest then
    if not self:trivial(item.rest) then
      local i = self:name("i")
      self:emit(format("for %s = %d, %s do local %s = inst[%s]", i, np + 1, n, v, i))
      self:check_child(item.rest, v, i .. " - 1", m, failed)
      self:emit("end")
    end
    self:emit(format("if %s then if %s then %s.all_items = true end else ok = false end end", c, A, A))
  else
    self:emit(format("if %s then if %s and %d > %s.items then %s.items = %d < %s and %d or %s end else ok = false end end",
      c, A, np, A, A, np, n, np, n))
  end
end

KW["contains"] = function(self, item)
  self:emit(format("if t == \"array\" and not contains(%s, inst, ctx, %s) then", self:k(item.slot), self.A))
  self:on_fail()
  self:emit("end")
end

KW["required"] = function(self, item)
  local names = item.names
  local test = ""
  if #names <= MAX_NAMES then
    -- which name is missing, and its error, is the helper's to say
    local missing = {}
    for i, name in ipairs(names) do
      missing[i] = format("inst[%s] == nil", self:str(name))
    end
    test = "(" .. concat(missing, " or ") .. ") and "
  end
  self:emit(format("if t == \"object\" and %snot check_required(inst, ctx, %s, %s) then", test, self:k(names),
    self:loc(item.where)))
  self:on_fail()
  self:emit("end")
end

KW["propertyCount"] = function(self, item)
  local c = self:name("c")
  self:emit(format("if t == \"object\" then local %s = count_members(inst)", c))
  local first = true
  if item.min then
    self:emit(format("if %s < %s then fail(ctx, %s, \"minProperties\", \"object has too few properties\")", c,
      self:num(item.min), self:loc(item.where_min)))
    self:on_fail()
    first = false
  end
  if item.max then
    self:emit(format("%s %s > %s then fail(ctx, %s, \"maxProperties\", \"object has too many properties\")",
      first and "if" or "elseif", c, self:num(item.max), self:loc(item.where_max)))
    self:on_fail()
  end
  self:emit("end end")
end

-- `properties`, `patternProperties` and `additionalProperties`.
KW["properties"] = function(self, item)
  local A = self.A
  local D = item.descriptor
  local names, list, additional = D.names, D.list, D.additional
  -- `additionalProperties` the code needn't run: absent, `true` or `{}`; or `false`, which the code
  -- looks for itself
  local open = additional == nil or self:trivial(additional)
  if additional ~= nil and open then
    D.mark_all = true
  end
  local fast = #names <= MAX_PROPERTIES and not D.patterns and (open or D.additional_false)
    and not self:throws_below(item)
  if not fast then
    if #names == 0 and not D.patterns and additional ~= nil and not D.additional_false then
      return self:map(item)
    end
    self:emit(format("if t == \"object\" and not object_props(inst, ctx, %s, F, %s, 0, nil) then", A, self:k(D)))
    self:on_fail()
    self:emit("end")
    return
  end
  -- the declared properties by name, in the order of `names`: the first failure hands over to
  -- `object_props` at its position
  local fp, se, m, v = self:name("fp"), self:name("se"), self:name("m"), "v"
  local any_call = false
  local exprs = {}
  for i, child in ipairs(list) do
    if not self:trivial(child) then
      exprs[i] = self:inline(child, v) or false
      if not exprs[i] then
        any_call = true
      end
    end
  end
  self:emit(format("if t == \"object\" then local %s, %s", fp, se))
  if any_call then
    self:emit(format("local %s = #ctx.errors", m))
  end
  self:emit(format("repeat local %s", v))
  for i, name in ipairs(names) do
    local child = list[i]
    if not self:trivial(child) then
      self:emit(format("%s = inst[%s]", v, self:str(name)))
      local e = exprs[i]
      if e then
        self:emit(format("if %s ~= nil and not %s then %s = %d break end", v, e, fp, i))
      else
        self:emit(format("if %s ~= nil and not F[%d](%s, ctx, nil) then %s = %d %s = take(ctx, %s) or EMPTY break end",
          v, child, v, fp, i, se, m))
      end
    end
  end
  if D.additional_false then
    local k = self:name("k")
    self:emit(format("for %s in pairs(inst) do if not %s[%s] then %s = %d break end end", k,
      self:k(D.pos or positions(D)), k, fp, #names + 1))
  end
  self:emit("until true")
  self:emit(format("if %s then if ctx.quiet > 0 or not object_props(inst, ctx, %s, F, %s, %s, %s) then", fp, A,
    self:k(D), fp, se))
  self:on_fail()
  self:emit(format("end elseif %s then mark_props(inst, %s, %s) end end", A, A, self:k(D)))
end

-- `additionalProperties` with a schema and nothing else on the members: a map. The loop is the one
-- the errors were always reported in.
function Batch:map(item)
  local A = self.A
  local index = item.descriptor.additional
  local k, v, m, c = self:name("k"), "v", self:name("m"), self:name("c")
  self:emit(format("if t == \"object\" then local %s, %s = #ctx.errors, true for %s, %s in pairs(inst) do", m, c, k, v))
  if self:trivial(index) then
    self:emit(format("if %s then %s.props[%s] = true end", A, A, k))
  else
    local e = self:inline(index, v)
    local test = e and format("%s or F[%d](%s, ctx, nil)", e, index, v) or format("F[%d](%s, ctx, nil)", index, v)
    self:emit(format("if %s then if %s then %s.props[%s] = true end else prefix(ctx, %s, %s)", test, A, A, k, m, k))
    self:emit(self:failed(format("%s = false %s = #ctx.errors", c, m)))
    self:emit("end")
  end
  self:emit(format("end if not %s then ok = false end end", c))
end

-- Whether a subschema of the properties could stop the whole validation, which the order the
-- members are checked in then decides.
function Batch:throws_below(item)
  local D = item.descriptor
  for _, child in ipairs(D.list) do
    if self.code.throws[child] then
      return true
    end
  end
  return D.additional ~= nil and self.code.throws[D.additional] or false
end

KW["propertyNames"] = function(self, item)
  self:emit(format("if t == \"object\" and not property_names(%s, inst, ctx) then", self:k(item.slot)))
  self:on_fail()
  self:emit("end")
end

KW["dependencies"] = function(self, item)
  self:emit(format("if t == \"object\" and not dependencies(%s, inst, ctx, %s) then", self:k(item.slot), self.A))
  self:on_fail()
  self:emit("end")
end

KW["allOf"] = function(self, item)
  local A = self.A
  local children = item.children
  if #children > MAX_LIST then
    local i = self:name("i")
    self:emit(format("local P = %s for %s = 1, %d do if not F[P[%s]](inst, ctx, %s) then", self:k(children), i,
      #children, i, A))
    self:on_fail()
    self:emit("end end")
    return
  end
  for _, child in ipairs(children) do
    if not self:trivial(child) then
      local e = self:inline(child, "inst")
      if e then
        self:emit(format("if not %s and not F[%d](inst, ctx, %s) then", e, child, A))
      else
        self:emit(format("if not F[%d](inst, ctx, %s) then", child, A))
      end
      self:on_fail()
      self:emit("end")
    end
  end
end

-- `anyOf`: with no annotations to collect, the branches in place until one passes; `any_of` runs
-- them again when none does, for the errors.
KW["anyOf"] = function(self, item)
  local A = self.A
  local slot = self:k(item.slot)
  local tests = {}
  for i, child in ipairs(item.children) do
    tests[i] = self:inline(child, "inst") or format("verdict(F[%d], inst, ctx, nil)", child)
    if i > MAX_LIST then
      tests = nil
      break
    end
  end
  if tests and #tests > 0 then
    -- the branches in order until one passes, as `any_of` tries them
    self:emit(format("if %s then if not any_of(%s, inst, ctx, %s) then", A, slot, A))
    self:on_fail()
    self:emit(format("end elseif not (%s) then any_of_failed(%s, inst, ctx)", concat(tests, " or "), slot))
    self:on_fail()
    self:emit("end")
  else
    self:emit(format("if not any_of(%s, inst, ctx, %s) then", slot, A))
    self:on_fail()
    self:emit("end")
  end
end

KW["oneOf"] = function(self, item)
  local A = self.A
  local slot = self:k(item.slot)
  local counts = {}
  for i, child in ipairs(item.children) do
    local e = i <= MAX_LIST and self:inline(child, "inst")
    if not e then
      counts = nil
      break
    end
    counts[i] = format("(%s and 1 or 0)", e)
  end
  if counts and #counts > 0 then
    -- every branch is an expression, which collects no annotation
    self:emit(format("if %s ~= 1 and not one_of(%s, inst, ctx, %s) then", concat(counts, " + "), slot, A))
  else
    self:emit(format("if not one_of(%s, inst, ctx, %s) then", slot, A))
  end
  self:on_fail()
  self:emit("end")
end

KW["not"] = function(self, item)
  local e = self:inline(item.child, "inst") or format("verdict(F[%d], inst, ctx, nil)", item.child)
  self:emit(format("if %s then fail(ctx, %s, \"not\", \"value matches the disallowed subschema\")", e,
    self:loc(item.where)))
  self:on_fail()
  self:emit("end")
end

-- `then` or `else` on the value.
function Batch:branch(index)
  if index == nil or self:trivial(index) then
    return
  end
  local e = self:inline(index, "inst")
  if e then
    self:emit(format("if not %s and not F[%d](inst, ctx, %s) then", e, index, self.A))
  else
    self:emit(format("if not F[%d](inst, ctx, %s) then", index, self.A))
  end
  self:on_fail()
  self:emit("end")
end

KW["if"] = function(self, item)
  local A = self.A
  local cond = self:inline(item.cond, "inst")
  if not item.then_ and not item.else_ then
    -- `if` alone collects annotations, and an expression collects none
    if not cond then
      local b = self:name("b")
      self:emit(format("if %s then local %s = new_ann() if verdict(F[%d], inst, ctx, %s) then merge(%s, %s) end end", A,
        b, item.cond, b, b, A))
    end
    return
  end
  if cond then
    self:emit("if " .. cond .. " then")
  else
    local b = self:name("b")
    self:emit(format("local %s = %s and new_ann() or nil if verdict(F[%d], inst, ctx, %s) then if %s then merge(%s, %s) end",
      b, A, item.cond, b, b, b, A))
  end
  self:branch(item.then_)
  self:emit("else")
  self:branch(item.else_)
  self:emit("end")
end

KW["unevaluatedItems"] = function(self, item)
  local c, cont, i, m = self:name("c"), self:name("s"), self:name("i"), self:name("m")
  self:emit(format("if t == \"array\" and not own.all_items then local %s, %s = true, own.contains", c, cont))
  self:emit(format("for %s = own.items + 1, #inst do if not (%s and %s[%s]) then local %s = #ctx.errors", i, cont, cont,
    i, m))
  self:emit(format("if not F[%d](inst[%s], ctx, nil) then", item.child, i))
  if item.is_false then
    self:emit(format("take(ctx, %s) fail(ctx, %s, \"unevaluatedItems\", \"item was not successfully evaluated\")", m,
      self:loc(item.where)))
  end
  self:emit(format("prefix(ctx, %s, %s - 1)", m, i))
  self:emit(self:failed(c .. " = false"))
  self:emit("end end end")
  self:emit(format("if %s then own.all_items = true else ok = false end end", c))
end

KW["unevaluatedProperties"] = function(self, item)
  local seen, k, v, m = self:name("s"), self:name("k"), self:name("v"), self:name("m")
  self:emit(format("if t == \"object\" and not own.all_props then local %s = own.props", seen))
  self:emit(format("for %s, %s in pairs(inst) do if not %s[%s] then local %s = #ctx.errors", k, v, seen, k, m))
  self:emit(format("if F[%d](%s, ctx, nil) then %s[%s] = true else", item.child, v, seen, k))
  if item.is_false then
    self:emit(format("take(ctx, %s) fail(ctx, %s, \"unevaluatedProperties\", \"property '\" .. %s .. \"' was not "
      .. "successfully evaluated\")", m, self:loc(item.where), k))
  else
    self:emit(format("prefix(ctx, %s, %s)", m, k))
  end
  self:emit(self:failed())
  self:emit("end end end end")
end

-- The function a validator runs first: the expression of its schema, when it has one.
function Batch:quick(index)
  local e = self:leaf(index, "inst", 0)
  if not e or e == "false" then
    return nil
  end
  return format("for _ = 1, 3 do Q[%d] = function(inst, ctx) return %s end end", index, e)
end

-- Schemas that may stop a validation ----------------------------------------------------------
--
-- No function here or in `write` makes a closure: one made for each compile, and compiled by
-- LuaJIT into the machine code of these long-lived functions as a constant, would keep what it
-- reaches (the plans of a dropped document) on the heap for good (ADR-295).

-- Appends to `inplace` the subschemas a plan applies to the same value, and to `below` those it
-- applies to parts of it.
local function edges(plan, inplace, below)
  if plan.kind ~= "schema" then
    return
  end
  if plan.ref then
    inplace[#inplace + 1] = plan.ref.target
  end
  for _, item in ipairs(plan.checks) do
    local kind = item.kind
    if kind == "allOf" or kind == "anyOf" or kind == "oneOf" then
      for _, c in ipairs(item.children) do
        inplace[#inplace + 1] = c
      end
    elseif kind == "not" then
      inplace[#inplace + 1] = item.child
    elseif kind == "if" then
      inplace[#inplace + 1] = item.cond
      if item.then_ then
        inplace[#inplace + 1] = item.then_
      end
      if item.else_ then
        inplace[#inplace + 1] = item.else_
      end
    elseif kind == "dependencies" then
      for _, d in ipairs(item.slot.schemas) do
        inplace[#inplace + 1] = d.index
      end
    elseif kind == "items" then
      for _, c in ipairs(item.prefix) do
        below[#below + 1] = c
      end
      if item.rest then
        below[#below + 1] = item.rest
      end
    elseif kind == "contains" or kind == "propertyNames" then
      below[#below + 1] = item.slot.index
    elseif kind == "properties" then
      local D = item.descriptor
      for _, c in ipairs(D.list) do
        below[#below + 1] = c
      end
      for _, p in ipairs(D.patterns or RUNTIME.EMPTY) do
        below[#below + 1] = p.index
      end
      if D.additional then
        below[#below + 1] = D.additional
      end
    elseif kind == "unevaluatedItems" or kind == "unevaluatedProperties" then
      below[#below + 1] = item.child
    end
  end
end

-- The subschemas of `plan` applied to the same value.
local function inplace_of(plan)
  local inplace = {}
  edges(plan, inplace, {})
  return inplace
end

-- Marks in `code.throws` each new function that could stop a validation with the error of a
-- reference that leads back to its own evaluation: one on a cycle of references and subschemas
-- applied to the same value, one with a dynamic reference (what it lands on depends on the way
-- there), and every one from which such a function can be reached. The functions of earlier
-- writes reach no new one, so their marks stand.
local function mark_throws(code, new)
  local plans, throws = code.plans, code.throws
  local is_new = {}
  for _, index in ipairs(new) do
    is_new[index] = true
  end
  -- cycles in place: Tarjan's strongly connected components over the in-place edges, without
  -- recursion (a chain of references can be long)
  local counter, stack, on_stack, number, low = 0, {}, {}, {}, {}
  local frames = {} -- { v, its in-place edges, the next one to follow }
  for _, root in ipairs(new) do
    if not number[root] then
      counter = counter + 1
      number[root], low[root] = counter, counter
      stack[#stack + 1] = root
      on_stack[root] = true
      frames[1] = { root, inplace_of(plans[root]), 1 }
      while #frames > 0 do
        local frame = frames[#frames]
        local v, out, i = frame[1], frame[2], frame[3]
        local w = out[i]
        if w then
          frame[3] = i + 1
          if w == v then
            frame.self_loop = true
          end
          if is_new[w] then
            if not number[w] then
              counter = counter + 1
              number[w], low[w] = counter, counter
              stack[#stack + 1] = w
              on_stack[w] = true
              frames[#frames + 1] = { w, inplace_of(plans[w]), 1 }
            elseif on_stack[w] and number[w] < low[v] then
              low[v] = number[w]
            end
          end
        else
          frames[#frames] = nil
          local parent = frames[#frames]
          if parent and low[v] < low[parent[1]] then
            low[parent[1]] = low[v]
          end
          if low[v] == number[v] then
            local first = #stack
            while stack[first] ~= v do
              first = first - 1
            end
            local cyclic = first < #stack or frame.self_loop
            for j = #stack, first, -1 do
              local member = stack[j]
              stack[j] = nil
              on_stack[member] = nil
              if cyclic then
                throws[member] = true
              end
            end
          end
        end
      end
    end
  end
  -- dynamic references, and what reaches a function that throws
  local users = {} -- index -> the new functions with an edge to it
  local queue = {}
  for _, index in ipairs(new) do
    local plan = plans[index]
    if plan.kind == "schema" then
      for _, item in ipairs(plan.checks) do
        if item.kind == "dynamicRef" or item.kind == "recursiveRef" then
          throws[index] = true
        end
      end
    end
    local inplace, below = {}, {}
    edges(plan, inplace, below)
    for _, list in ipairs({ inplace, below }) do
      for _, w in ipairs(list) do
        local u = users[w]
        if not u then
          u = {}
          users[w] = u
        end
        u[#u + 1] = index
      end
    end
    if throws[index] then
      queue[#queue + 1] = index
    end
  end
  for w in pairs(users) do
    if not is_new[w] and throws[w] then
      queue[#queue + 1] = w
    end
  end
  local i = 1
  while i <= #queue do
    local w = queue[i]
    i = i + 1
    for _, u in ipairs(users[w] or RUNTIME.EMPTY) do
      if not throws[u] then
        throws[u] = true
        queue[#queue + 1] = u
      end
    end
  end
end

-- Loading ------------------------------------------------------------------------------------

local CHUNK_NAME = "=apigenie.openapi.schema_code"
local ENV = setmetatable({}, { __newindex = function()
  error("generated schema code may not set globals", 2)
end })

local function load_chunk(text)
  if _VERSION == "Lua 5.1" and not rawget(_G, "jit") then
    local fn, err = loadstring(text, CHUNK_NAME)
    if fn then
      setfenv(fn, ENV)
    end
    return fn, err
  end
  local fn, err = load(text, CHUNK_NAME, "t", ENV)
  if fn and rawget(_G, "jit") then
    -- the same functions without their names of locals and lines, which take a third of their
    -- memory: LuaJIT's own bytecode of the code just parsed
    fn, err = load(string.dump(fn, true), CHUNK_NAME, "b", ENV)
  end
  return fn, err
end

-- The code of a compiler: its functions by number, and the plans they are written from. With
-- `first_only`, its functions are written for validators that stop at the first failure: they
-- never run with `ctx.all`.
function M.new(max_depth, first_only)
  return {
    first_only = first_only or false,
    F = {}, -- number -> function, once loaded
    Q = {}, -- number -> the quick function of a validator's schema
    count = 0,
    plans = {}, -- number -> plan
    unwritten = {}, -- numbers planned since the last write
    quick = {}, -- numbers whose quick function is wanted
    throws = {}, -- number -> true for a function that may stop a validation
    not_leaf = {}, -- number -> true once known to have no expression
    max_depth = max_depth,
  }
end

-- A new function number, for `plan` (which may be filled in later).
function M.add(code, plan)
  local index = code.count + 1
  code.count = index
  code.plans[index] = plan
  local unwritten = code.unwritten
  unwritten[#unwritten + 1] = index
  return index
end

-- Asks for the quick function of the validator of function `index`.
function M.want_quick(code, index)
  if code.Q[index] == nil and not code.quick[index] then
    code.quick[index] = true
  end
end

-- What `discard` goes back to: the functions planned so far.
function M.mark(code)
  return #code.unwritten
end

-- Forgets the functions planned since `mark` (a compile that failed): they are never written, and
-- no validator calls them.
function M.discard(code, mark)
  local unwritten = code.unwritten
  for i = #unwritten, mark + 1, -1 do
    local index = unwritten[i]
    unwritten[i] = nil
    code.plans[index] = nil
    code.quick[index] = nil
    if code.always == index then
      code.always = nil
    end
    if code.never == index then
      code.never = nil
    end
  end
end

-- A chunk of code being put together: `parts` of `size` characters, and the constants `K` (with
-- `kindex`, where each is) its functions read.
local function new_chunk(batch)
  batch.K, batch.kindex, batch.memo = {}, {}, {}
  batch.parts, batch.size = {}, 0
end

local function flush(batch)
  local parts = batch.parts
  if #parts == 0 then
    return true
  end
  local fn, err = load_chunk(HEADER .. concat(parts, "\n"))
  if not fn then
    return nil, err
  end
  local code = batch.code
  fn(code.F, code.Q, batch.K, RUNTIME)
  new_chunk(batch)
  return true
end

local function add_text(batch, text)
  local parts = batch.parts
  parts[#parts + 1] = text
  batch.size = batch.size + #text
  if batch.size > MAX_CHUNK then
    return flush(batch)
  end
  return true
end

local function write(code)
  local new = code.unwritten
  local wanted = code.quick
  code.unwritten, code.quick = {}, {}
  if #new == 0 and next(wanted) == nil then
    return true
  end
  mark_throws(code, new)
  local batch = setmetatable({ code = code, max_depth = code.max_depth, first_only = code.first_only }, Batch)
  new_chunk(batch)
  for _, index in ipairs(new) do
    local ok, err = add_text(batch, batch:func(index))
    if not ok then
      return nil, err
    end
  end
  for index in pairs(wanted) do
    local text = batch:quick(index)
    if text then
      local ok, err = add_text(batch, text)
      if not ok then
        return nil, err
      end
    else
      code.Q[index] = false
    end
  end
  return flush(batch)
end

-- Writes and loads the functions planned since the last write. Returns true, or nil and why the
-- code can't be loaded (a bug: the code is written to load); after a failure none of the code's
-- functions is used again.
function M.write(code)
  if code.broken then
    return nil, code.broken
  end
  local ok, err = write(code)
  if not ok then
    -- some of the functions are missing: none of them is used
    code.broken = err
  end
  return ok, err
end

return M
