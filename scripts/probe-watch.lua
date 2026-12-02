-- Watches the plugin's streamed requests on the wire for the first bytes and the whole answer.
-- Each request is tied to the record expected when it is sent, by the request table itself: two
-- requests with the same body can run at once (--runs 2), and a retry sends the same table (#54).
local M = {}

---@param real_stream fun(req: table, on_data: fun(bytes: string), cb: function): any
function M.new(real_stream)
  local records = setmetatable({}, { __mode = "k" })
  local expected
  local w = {}

  ---The record the next new request belongs to.
  function w.expect(record)
    expected = record
  end

  function w.stream(req, on_data, cb)
    records[req] = records[req] or assert(expected, "a request was sent without a record")
    expected = nil
    local r = records[req]
    return real_stream(req, function(bytes)
      r.first_byte = r.first_byte or r.since()
      r.body[#r.body + 1] = bytes
      on_data(bytes)
    end, cb)
  end

  return w
end

return M
