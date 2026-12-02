-- scripts/proofread-probe-live.lua watches each request on the wire. With --runs 2, two requests
-- with the same body ran at once and the second answer went into the first one's record (#54).
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
local watch = dofile(root .. "/scripts/probe-watch.lua")

describe("the live probe's watch", function()
  local sent, w
  before_each(function()
    sent = {}
    w = watch.new(function(req, on_data, cb)
      sent[#sent + 1] = { req = req, on_data = on_data, cb = cb }
      return { cancel = function() end }
    end)
  end)

  local function record(t)
    return {
      body = {},
      since = function()
        return t
      end,
    }
  end

  local function send(req)
    local seen = {}
    w.stream(req, function(bytes)
      seen[#seen + 1] = bytes
    end, function() end)
    return seen
  end

  it("keeps the answers of two requests with the same body apart", function()
    local a, b = record(1), record(2)
    w.expect(a)
    local seen_a = send({ body = "same" })
    w.expect(b)
    send({ body = "same" })
    sent[2].on_data("B1")
    sent[1].on_data("A1")
    sent[2].on_data("B2")
    assert.same({ "A1" }, a.body)
    assert.same({ "B1", "B2" }, b.body)
    assert.same({ 1, 2 }, { a.first_byte, b.first_byte })
    assert.same({ "A1" }, seen_a) -- the plugin still gets its own bytes
  end)

  it("adds a retry's answer to the record of the request it repeats", function()
    local a, b = record(1), record(2)
    local req = { body = "same" }
    w.expect(a)
    send(req)
    w.expect(b)
    send({ body = "same" })
    send(req) -- the plugin retries with the same request
    sent[3].on_data("R")
    assert.same({ "R" }, a.body)
    assert.same({}, b.body)
  end)
end)
