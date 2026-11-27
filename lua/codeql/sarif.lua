local util = require "codeql.util"
local config = require "codeql.config"
local vim = vim

local M = {}

-- process a SARIF file and returns a table of issues
-- each issue is a table with the following fields:
---- is_folded: true if the issue is folded in the panel
---- paths: list of paths
---- active_path: active path index
---- hidden: true if the issue is hidden
---- node: primary node of the actie path
---- query_id: the id of the query generating the issue
-- each path is a list of nodes where each node is a table with the following fields:
---- label: label of the node
---- mark: mark (bullet)
---- filename: filename of the node
---- line: line number of the node
---- visitable: whether the node points to a visitable location
---- url: location of the node
-- the url is a table with the following fields:
---- uri: path of the file
---- startLine: line number of the node
---- endLine: line number of the node
---- startColumn: start column number of the node
---- endColumn: end column number of the node

-- removes the escapes of [, ] and \ from TEXT, and puts it on a single line
local function plain(text)
  text = text:gsub("[ \t]*\r?\n[ \t]*", " ")
  return (text:gsub("\\([%[%]\\])", "%1"))
end

-- splits the SARIF MESSAGE into its text, with its [text](id) links
-- swapped for their text, and those links, as { from, to, id } byte ranges
-- of the text from 0, without `to`.  Brackets and backslashes are escaped
-- with a backslash, so only an unescaped [ starts a link.
function M.parse_message(message)
  local parts, links, length = {}, {}, 0
  local function add(text, id)
    text = plain(text)
    if id then
      table.insert(links, { from = length, to = length + #text, id = id })
    end
    table.insert(parts, text)
    length = length + #text
  end
  local i, start = 1, 1
  while i <= #message do
    local char = message:sub(i, i)
    if char == "\\" then
      i = i + 2
    elseif char == "[" then
      -- the link text has escaped characters or none of [, ] and \
      local j = i + 1
      while j <= #message and not message:sub(j, j):match "[%[%]\\]" do
        j = j + 1
      end
      while message:sub(j, j) == "\\" and message:sub(j + 1, j + 1):match "[%[%]\\]" do
        j = j + 2
        while j <= #message and not message:sub(j, j):match "[%[%]\\]" do
          j = j + 1
        end
      end
      local id = message:sub(j, j) == "]" and message:match("^%((%d+)%)", j + 1)
      if id then
        add(message:sub(start, i - 1))
        add(message:sub(i + 1, j - 1), tonumber(id))
        i = j + #id + 3
        start = i
      else
        i = i + 1
      end
    else
      i = i + 1
    end
  end
  add(message:sub(start))
  return table.concat(parts), links
end

-- the node of each related location of the SARIF RESULT, by its id
local function related_nodes(result, versionControlProvenance)
  local related = {}
  for _, l in ipairs(result.relatedLocations or {}) do
    local region = l.physicalLocation and l.physicalLocation.region
    if l.id and region and region.startLine then
      local uri = l.physicalLocation.artifactLocation.uri
      local uriBaseId = l.physicalLocation.artifactLocation.uriBaseId
      if uriBaseId then
        uri = string.format("file:%s/%s", uriBaseId, uri)
      end
      related[l.id] = {
        label = l.message and plain(l.message.text) or "",
        mark = "→",
        filename = util.uri_to_fname(uri) or uri,
        line = region.startLine,
        visitable = true,
        versionControlProvenance = versionControlProvenance,
        url = {
          uri = uri,
          startLine = region.startLine,
          endLine = region.endLine or region.startLine,
          startColumn = region.startColumn or -1,
          endColumn = region.endColumn or -1,
        },
      }
    end
  end
  return related
end

-- NODE with its label set to the SARIF MESSAGE, its links going to the
-- RELATED nodes, see `M.parse_message`
local function with_message(node, message, related)
  local links
  node.label, links = M.parse_message(message)
  for _, link in ipairs(links) do
    if related[link.id] then
      node.links = node.links or {}
      table.insert(node.links, { from = link.from, to = link.to, node = related[link.id] })
    end
  end
  return node
end

-- OPTS.path is the SARIF file, or OPTS.decoded its already decoded contents,
-- and OPTS.results the results to process, all of them by default
function M.process_sarif(opts)
  local decoded = opts.decoded
  if not decoded then
    if not util.is_file(opts.path) then
      return
    end
    decoded = util.read_json_file(opts.path)
    if not decoded then
      return
    end
  end
  config.sarif.path = opts.path

  -- TODO: handle multiple runs if thats even a thing
  local results = opts.results or decoded.runs[1].results or {}

  -- check if the SARIF file contains source code artifacts
  local artifacts = decoded.runs[1].artifacts
  if artifacts then
    for _, artifact in ipairs(artifacts) do
      if artifact.contents then
        config.sarif.hasArtifacts = true
        break
      end
    end
  end

  local versionControlProvenance
  if decoded.runs[1].versionControlProvenance then
    versionControlProvenance = decoded.runs[1].versionControlProvenance[1]
  end

  if not opts.results then
    util.message("Sarif: " .. opts.path)
    util.message("Results: " .. #results)
  end

  local issues = {}

  for i, r in ipairs(results) do
    local message = r.message.text
    local query_id = r.ruleId
    local related = related_nodes(r, versionControlProvenance)

    if r.codeFlows == nil then
      -- results with NO codeFlows
      local nodes = {}
      local locations = {}
      --- location relevant to understanding the result.
      if r.relatedLocations then
        for _, v in ipairs(r.relatedLocations) do
          table.insert(locations, v)
        end
      end
      --- location where the result occurred
      if r.locations then
        for _, v in ipairs(r.locations) do
          table.insert(locations, v)
        end
      end
      for j, l in ipairs(locations) do
        local label, mark
        if l.message then
          label = l.message.text or message
        else
          label = message
        end
        if #r.locations == j then
          mark = "⦿"
        else
          mark = "→"
        end
        local uri = l.physicalLocation.artifactLocation.uri
        local uriBaseId = l.physicalLocation.artifactLocation.uriBaseId
        if uriBaseId then
          uri = string.format("file:%s/%s", uriBaseId, uri)
        end
        local region = l.physicalLocation.region

        local node = {
          label = label,
          mark = mark,
          filename = util.uri_to_fname(uri) or uri,
          line = region and region.startLine or -1,
          visitable = region or false,
          versionControlProvenance = versionControlProvenance,
          url = {
            uri = uri,
            startLine = region and region.startLine or -1,
            endLine = region and region.endLine or region.startLine,
            startColumn = region and region.startColumn or -1,
            endColumn = region and region.endColumn or -1,
          },
        }

        with_message(node, label, related)

        -- check if the SARIF file contains source code snippets
        if l.physicalLocation.contextRegion and l.physicalLocation.contextRegion.snippet then
          config.sarif.hasSnippets = true
          node.contextRegion = l.physicalLocation.contextRegion
        end

        table.insert(nodes, node)
      end

      -- create issue
      local primary_node = nodes[#nodes]
      local issue = {
        is_folded = true,
        paths = { nodes },
        active_path = 1,
        hidden = false,
        node = primary_node,
        query_id = query_id,
      }
      table.insert(issues, issue)
    else
      -- each result contains a codeflow that groups a source
      local paths = {}
      for _, c in ipairs(r.codeFlows) do
        for _, t in ipairs(c.threadFlows) do
          -- each threadFlow contains all reached sinks for
          -- codeFlow source
          -- we can treat a threadFlow as a "regular" dataflow
          -- first element is source, last one is sink
          local nodes = {}
          for j, l in ipairs(t.locations) do
            local mark
            if 1 == j then
              mark = "⭃"
            elseif #t.locations == j then
              mark = "⦿"
            else
              mark = "→"
            end
            local uri = l.location.physicalLocation.artifactLocation.uri
            local uriBaseId = l.location.physicalLocation.artifactLocation.uriBaseId
            if uriBaseId then
              uri = string.format("file:%s/%s", uriBaseId, uri)
            end
            local region = l.location.physicalLocation.region
            if region and region.startLine and not region.endLine then
              region.endLine = region.startLine
            end
            local node
            if region then
              node = {
                label = l.location.message.text,
                mark = mark,
                filename = util.uri_to_fname(uri) or uri,
                line = region.startLine,
                visitable = true,
                versionControlProvenance = versionControlProvenance,
                url = {
                  uri = uri,
                  startLine = region.startLine,
                  endLine = region.endLine,
                  startColumn = region.startColumn,
                  endColumn = region.endColumn,
                },
              }
            else
              node = {
                label = l.location.message.text,
                mark = mark,
                filename = util.uri_to_fname(uri) or uri,
                line = -1,
                visitable = false,
                versionControlProvenance = versionControlProvenance,
                url = {
                  uri = uri,
                  startLine = -1,
                  endLine = -1,
                  startColumn = -1,
                  endColumn = -1,
                },
              }
            end

            -- check if the SARIF file contains source code snippets
            if l.location.physicalLocation.contextRegion and l.location.physicalLocation.contextRegion.snippet then
              config.sarif.hasSnippets = true
              node.contextRegion = l.location.physicalLocation.contextRegion
            end

            table.insert(nodes, node)
          end

          -- group code flows with same source and sink
          -- into a single issue with different paths
          if not opts.max_length or opts.max_length == -1 or #nodes <= opts.max_length then
            local source = nodes[1]
            local sink = nodes[#nodes]
            local source_key = source.filename
              .. "::"
              .. source.url.startLine
              .. "::"
              .. source.url.endLine
              .. "::"
              .. source.url.startColumn
              .. "::"
              .. source.url.endColumn
            local sink_key = sink.filename
              .. "::"
              .. sink.url.startLine
              .. "::"
              .. sink.url.endLine
              .. "::"
              .. sink.url.startColumn
              .. "::"
              .. sink.url.endColumn
            local key = source_key .. "::" .. sink_key

            if not paths[key] then
              paths[key] = {}
            end
            local _path = paths[key]
            local message_node = with_message({
              mark = "≔",
              filename = nil,
              line = nil,
              visitable = false,
              url = nil,
            }, r.message.text, related)
            table.insert(nodes, message_node)
            table.insert(_path, nodes)
            paths[key] = _path
          end
        end
      end

      -- create issue
      --- issue label
      for _, p in pairs(paths) do
        local primary_node
        if opts.group_by == "sink" then
          -- last node is the message node, so sink is #nodes - 1
          primary_node = p[1][#p[1] - 1]
        elseif opts.group_by == "source" then
          -- first node is the message node, so source is 1
          primary_node = p[1][1]
        else
          -- default to source
          primary_node = p[1][1]
        end
        local issue = {
          is_folded = true,
          paths = p,
          active_path = 1,
          hidden = false,
          node = primary_node,
          query_id = query_id,
        }
        table.insert(issues, issue)
      end
    end
  end
  return issues
end

return M
