-- Path templates (`/pets/{petId}`, `/reports/{year}-{month}.json`) and the router that finds the
-- operation of a method and a path.
--
-- A parameter matches a non-empty run of characters other than '/', the longest one that lets the
-- rest of its segment match. A trailing slash is ignored on both sides. Among the templates a path
-- matches, the most specific wins: literal segments beat segments with parameters, from the left;
-- then more segments; then fewer parameters; then document order.

local M = {}

local function escape(s)
  return (s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

-- { text, segments = { { literal = bool } }, names = { ... }, pattern } or nil and an error.
function M.parse(text)
  local rest = text:gsub("^/", ""):gsub("/$", "")
  local t = { text = text, segments = {}, names = {} }
  local pattern = { "^" }
  if rest ~= "" then
    for segment in (rest .. "/"):gmatch("([^/]*)/") do
      local literal = true
      local pos = 1
      pattern[#pattern + 1] = "/"
      local seg_start = #pattern + 1
      while pos <= #segment do
        local open = segment:find("{", pos, true)
        local lit = segment:sub(pos, (open or #segment + 1) - 1)
        if lit:find("}", 1, true) then
          return nil, "unbalanced braces"
        end
        pattern[#pattern + 1] = escape(lit)
        if not open then
          break
        end
        local close = segment:find("}", open, true)
        if not close then
          return nil, "unbalanced braces"
        end
        local name = segment:sub(open + 1, close - 1)
        if name == "" or name:find("{", 1, true) then
          return nil, "empty or nested parameter name"
        end
        t.names[#t.names + 1] = name
        pattern[#pattern + 1] = "([^/]+)"
        literal = false
        pos = close + 1
      end
      local seg = { literal = literal }
      if literal then
        seg.text = segment
      else
        -- the segment's own pattern, from where it starts in `pattern`
        seg.pattern = "^" .. table.concat(pattern, "", seg_start) .. "$"
      end
      t.segments[#t.segments + 1] = seg
    end
  end
  pattern[#pattern + 1] = "$"
  t.pattern = table.concat(pattern)
  return t
end

-- The raw (still percent-encoded) captures by name, or nil.
function M.match(t, path)
  local rest = path
  if rest:sub(1, 1) ~= "/" then
    rest = "/" .. rest
  end
  if #rest > 1 and rest:sub(-1) == "/" then
    rest = rest:sub(1, -2)
  end
  if rest == "/" then
    rest = ""
  end
  local found = { rest:match(t.pattern) }
  if found[1] == nil and not (#t.names == 0 and rest:match(t.pattern)) then
    return nil
  end
  local captures = {}
  for i, name in ipairs(t.names) do
    if captures[name] == nil then
      captures[name] = found[i]
    end
  end
  return captures
end

-- < 0 when `a` is more specific than `b`.
function M.compare(a, b)
  local common = math.min(#a.segments, #b.segments)
  for i = 1, common do
    local left, right = a.segments[i].literal, b.segments[i].literal
    if left ~= right then
      return left and -1 or 1
    end
  end
  if #a.segments ~= #b.segments then
    return #a.segments > #b.segments and -1 or 1
  end
  if #a.names ~= #b.names then
    return #a.names < #b.names and -1 or 1
  end
  return 0
end

local Router = {}
Router.__index = Router

-- Templates are kept in a tree of their segments: a literal segment is a table lookup, a segment
-- with parameters a pattern tried only below the literal segments before it. A path is split once,
-- the tree gives the templates it matches, and of those the most specific wins (`compare`, then
-- document order), as before.
local function new_node()
  return { lit = {}, params = {}, by_pattern = {}, routes = nil }
end

function M.new()
  return setmetatable({ routes = {}, tree = new_node(), ranked = true }, Router)
end

-- Adds `handle` for `method` (upper case) on the template.
function Router:add(t, method, handle)
  if self.sealed then
    error("a sealed router takes no more routes", 2)
  end
  for _, route in ipairs(self.routes) do
    if route.template.text == t.text then
      route.methods[#route.methods + 1] = { method = method, handle = handle }
      route.allowed = nil
      self.ranked = false
      return
    end
  end
  local route = { template = t, methods = { { method = method, handle = handle } } }
  local position = #self.routes + 1
  while position > 1 and M.compare(t, self.routes[position - 1].template) < 0 do
    position = position - 1
  end
  table.insert(self.routes, position, route)
  self.ranked = false
  local node = self.tree
  for _, seg in ipairs(t.segments) do
    local child
    if seg.literal then
      child = node.lit[seg.text]
      if not child then
        child = new_node()
        node.lit[seg.text] = child
      end
    else
      child = node.by_pattern[seg.pattern]
      if not child then
        child = new_node()
        node.by_pattern[seg.pattern] = child
        -- a segment that is one parameter takes any non-empty segment whole
        node.params[#node.params + 1] = { pattern = seg.pattern, node = child,
          whole = seg.pattern == "^([^/]+)$" }
      end
    end
    node = child
  end
  node.routes = node.routes or {}
  node.routes[#node.routes + 1] = route
end

local function methods_of(route)
  local list = route.allowed
  if not list then
    list = {}
    for i, m in ipairs(route.methods) do
      list[i] = m.method
    end
    route.allowed = list
  end
  return list
end

local sub, find, match, byte = string.sub, string.find, string.match, string.byte

-- Matching doesn't yield, so one set of scratch buffers serves every match: the path's segments,
-- the captures on the way down, and those of the best route with the method.
local seg, seg_n = {}, 0
local values, best_values = {}, {}
local best_any, best_route, best_handle, best_n

-- Splits the path into `seg`, normalized as `M.match` does: "" and "/" have no segments, one
-- trailing slash is ignored.
local function split_path(path)
  local rest = path
  if sub(rest, 1, 1) ~= "/" then
    rest = "/" .. rest
  end
  if #rest > 1 and sub(rest, -1) == "/" then
    rest = sub(rest, 1, -2)
  end
  seg_n = 0
  if rest == "/" or rest == "" then
    return
  end
  local pos = 2
  while true do
    local slash = find(rest, "/", pos, true)
    seg_n = seg_n + 1
    if not slash then
      seg[seg_n] = sub(rest, pos)
      return
    end
    seg[seg_n] = sub(rest, pos, slash - 1)
    pos = slash + 1
  end
end

-- Walks the tree below `node` for segments i.., with n captures so far, keeping the most specific
-- route (the lowest rank) and the most specific one with `method`.
local function walk(node, i, n, method)
  if i > seg_n then
    local routes = node.routes
    if routes then
      for r = 1, #routes do
        local route = routes[r]
        local rank = route.rank
        if not best_any or rank < best_any.rank then
          best_any = route
        end
        if not best_route or rank < best_route.rank then
          local handle = route.by_method[method]
          if handle ~= nil then
            best_route, best_handle, best_n = route, handle, n
            for v = 1, n do
              best_values[v] = values[v]
            end
          end
        end
      end
    end
    return
  end
  local segment = seg[i]
  local child = node.lit[segment]
  if child then
    walk(child, i + 1, n, method)
  end
  local params = node.params
  for p = 1, #params do
    local param = params[p]
    if param.whole then
      if segment ~= "" then
        values[n + 1] = segment
        walk(param.node, i + 1, n + 1, method)
      end
    else
      local caps = { match(segment, param.pattern) }
      if caps[1] ~= nil then
        for k = 1, #caps do
          values[n + k] = caps[k]
        end
        walk(param.node, i + 1, n + #caps, method)
      end
    end
  end
end

-- What `descend` reads of a node: `plain` when no parameter starts there, `param` the node of its
-- one parameter when that takes a whole segment and is the only one, `only` the one route that
-- ends there.
local function prepare(node)
  local params = node.params
  node.plain = #params == 0
  node.param = #params == 1 and params[1].whole and params[1].node or nil
  local routes = node.routes
  node.only = routes and #routes == 1 and routes[1] or nil
  for _, child in pairs(node.lit) do
    prepare(child)
  end
  for i = 1, #params do
    prepare(params[i].node)
  end
end

-- Ranks the routes and prepares what a match reads; `match` and `route` call it after an `add`.
function Router:rank()
  for i, route in ipairs(self.routes) do
    route.rank = i
    local by_method = {}
    for _, m in ipairs(route.methods) do
      if by_method[m.method] == nil then
        by_method[m.method] = m.handle
      end
    end
    route.by_method = by_method
    methods_of(route)
  end
  prepare(self.tree)
  self.ranked = true
end

-- The table of every sealed node that has no literal child, and of every one without a
-- parameter: nothing writes to it.
local NONE = {}

local function seal(node)
  node.by_pattern = nil
  local params = node.params
  for i = 1, #params do
    seal(params[i].node)
  end
  if next(node.lit) == nil then
    node.lit = NONE
  else
    for _, child in pairs(node.lit) do
      seal(child)
    end
  end
  if #params == 0 then
    node.params = NONE
  end
end

-- The first list of `lists` with the strings of `list`, which it joins when it is the first.
local function one(lists, list)
  local same = table.concat(list, "/")
  local known = lists[same]
  if not known then
    known = list
    lists[same] = known
  end
  return known
end

-- Says that no route will be added, and lets go of what only adding one reads: the segments and
-- the pattern of each template (so `M.match` and `M.compare` no longer take them), each route's
-- list of methods and each node's parameters by pattern. For a router that is built once, as a
-- spec's is: the one of GitHub's 842 paths keeps less than half of what it did.
function Router:seal()
  if not self.ranked then
    self:rank()
  end
  -- routes with the same methods, and templates with the same parameters, share the list
  local lists = {}
  for _, route in ipairs(self.routes) do
    route.methods = nil
    route.allowed = one(lists, route.allowed)
    local t = route.template
    t.segments, t.pattern = nil, nil
    t.names = one(lists, t.names)
  end
  seal(self.tree)
  self.sealed = true
end

-- The whole search: every template the path matches, the most specific one and the most specific
-- one with the method. `path` is the routed part of the request's path.
-- "found", handle, the number of captures (in `caps`), the route; "method_not_allowed", nil, 0,
-- the most specific route; or "not_found".
function Router:search(method, path, caps)
  if not self.ranked then
    self:rank()
  end
  split_path(path)
  best_any, best_route, best_handle, best_n = nil, nil, nil, 0
  walk(self.tree, 1, 0, method)
  local route, handle, n = best_route, best_handle, best_n
  local any = best_any
  best_any, best_route, best_handle = nil, nil, nil
  if not any then
    return "not_found"
  end
  if not route then
    return "method_not_allowed", nil, 0, any
  end
  for i = 1, n do
    caps[i] = best_values[i]
  end
  return "found", handle, n, route
end

-- The way most requests take through the tree, without a loop: LuaJIT can't compile a loop that
-- mostly runs once or twice, gives up on it, and from then on throws away every trace that
-- reaches it, the caller's too. So `descend` calls itself in tail position, once per segment. It
-- follows the literal child where there is one and the node's one whole-segment parameter
-- otherwise, which is the order `compare` ranks templates in: the first route it reaches is the
-- most specific one the path matches.
--
-- Where it follows a literal segment that the node's parameter would take too, it keeps that one
-- way back (`alt_*`: the node, where the segment starts, the captures before it) and takes it at
-- a dead end. A second way back while the first is open isn't kept (`alt_lost`), and then
-- `search` decides, as it does where a node has several parameters, one that is part of a
-- segment, or templates that share all their segments.
local alt_node, alt_pos, alt_n, alt_lost

local descend, dead_end

-- Takes the way back: the segment at `alt_pos` is the parameter of `alt_node`.
local function go_back(path, caps)
  local node, pos, n = alt_node, alt_pos, alt_n
  alt_node = nil
  local slash = find(path, "/", pos, true)
  n = n + 1
  if slash then
    caps[n] = sub(path, pos, slash - 1)
    if slash ~= #path then
      return descend(node.param, path, slash + 1, caps, n)
    end
  else
    caps[n] = sub(path, pos)
  end
  local child = node.param
  local route = child.only
  if route then
    return route, n
  end
  if child.routes then
    return nil, n
  end
  return dead_end(path, caps, n)
end

dead_end = function(path, caps, n)
  if alt_lost then
    return nil, n
  end
  if alt_node then
    return go_back(path, caps)
  end
  return false, n
end

-- path[pos..] is what is left of the path, `n` the captures so far (in `caps`). A slash that ends
-- the path is the one trailing slash that is ignored.
-- Returns the most specific route the path matches, false when it matches none, or nil when
-- `search` has to decide; then the number of captures.
--
-- It takes no more than it needs, and keeps few locals: every value that is alive where a branch
-- leaves a compiled trace, here and in every function on the way here, needs one of LuaJIT's
-- fourteen registers when the branch is compiled, and a branch that needs more is not compiled
-- at all ("register coalescing too complex"): it runs in the interpreter from then on.
descend = function(node, path, pos, caps, n)
  local slash = find(path, "/", pos, true)
  local segment
  if slash then
    segment = sub(path, pos, slash - 1)
    if slash == #path then
      slash = nil
    end
  else
    segment = sub(path, pos)
  end
  local child = node.lit[segment]
  if child then
    if not node.plain then
      if alt_node or not node.param then
        alt_lost = true
      elseif segment ~= "" then
        alt_node, alt_pos, alt_n = node, pos, n
      end
    end
  else
    child = node.param
    if not child then
      if node.plain then
        return dead_end(path, caps, n)
      end
      return nil, n
    end
    if segment == "" then
      return dead_end(path, caps, n)
    end
    n = n + 1
    caps[n] = segment
  end
  if slash then
    return descend(child, path, slash + 1, caps, n)
  end
  local route = child.only
  if route then
    return route, n
  end
  if child.routes then
    return nil, n
  end
  return dead_end(path, caps, n)
end

-- Routes path[from..], the part of a request's path below a base path, and writes the raw (still
-- percent-encoded) values of the template's parameters into `caps`, in the template's order.
-- Returns as `search` does, with the same answers.
function Router:route(method, path, from, caps)
  if not self.ranked then
    self:rank()
  end
  -- normalized as `split_path` does: a leading slash may be missing, one trailing slash is
  -- ignored. `from` moves past the leading slash, and nothing else stays in a local.
  local empty
  do
    local last = #path
    if last > from and byte(path, last) == 47 then
      last = last - 1
    end
    if byte(path, from) == 47 then
      from = from + 1
    end
    empty = from > last
  end
  local route, n
  alt_node, alt_lost = nil, false
  if empty then
    local tree = self.tree
    route, n = tree.only, 0
    if route == nil and not tree.routes then
      route = false
    end
  else
    route, n = descend(self.tree, path, from, caps, 0)
  end
  if route then
    local handle = route.by_method[method]
    if handle ~= nil then
      alt_node = nil
      return "found", handle, n, route
    end
    if not alt_lost then
      if not alt_node then
        -- the only template the path matches
        return "method_not_allowed", nil, 0, route
      end
      -- the way back may reach a second template, less specific, that has the method
      local other, m = go_back(path, caps)
      if other then
        handle = other.by_method[method]
        if handle ~= nil then
          alt_node = nil
          return "found", handle, m, other
        end
      end
      if other ~= nil and not alt_node and not alt_lost then
        return "method_not_allowed", nil, 0, route
      end
    end
  elseif route == false then
    return "not_found"
  end
  alt_node = nil
  return self:search(method, "/" .. sub(path, from), caps)
end

-- "found", handle, captures, allowed methods; "method_not_allowed", nil, nil, allowed methods;
-- or "not_found".
function Router:match(method, path)
  local caps = {}
  local status, handle, _, route = self:route(method, path, 1, caps)
  if status == "not_found" then
    return "not_found", nil, nil, nil
  end
  if status == "method_not_allowed" then
    return "method_not_allowed", nil, nil, methods_of(route)
  end
  local captures = {}
  local names = route.template.names
  for i = 1, #names do
    local name = names[i]
    if captures[name] == nil then
      captures[name] = caps[i]
    end
  end
  return "found", handle, captures, methods_of(route), route.template.text
end

return M
