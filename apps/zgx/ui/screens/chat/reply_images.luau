-- The pictures a reply names (`![alt](path)`), as Zeron's transcript draws them (crates/ui/src/reply_images.rs): only a path on the chat's own device, absolute or

local M = {}

export type Picture = {
	state: "loading" | "ready" | "failed",
	src: string?,
	error: string?,
	path: string?,
	here: boolean?,
	tries: number?,
	retry: number?,
}
export type Pictures = {
	resolve: (src: string) -> Picture?,
	fetch: (src: string) -> (),
}
type Session = { id: string, device: string?, cwd: string? }

local PICTURES = ui.state("reply_images", {} :: { [string]: Picture })
local LOADS = 4
local BACKOFF = { 3000, 10000, 30000, 90000 }
local running = 0
local waiting: { () -> () } = {}

M.read = function(target: { chat: string, device: string? }, path: string): any
	return ui.call("files.chat_image", { target = target, path = path })
end

local function has_scheme(src: string): boolean
	local scheme = string.match(src, "^([%a][%w%+%-%.]*):")
	return scheme ~= nil and #scheme > 1
end

local RASTER = { png = true, jpg = true, jpeg = true, webp = true, gif = true }

function M.whole(path: string): boolean
	return string.sub(path, 1, 1) == "/" or string.match(path, "^%a:[\\/]") ~= nil
end

function M.path(src: string, cwd: string?): string?
	src = string.match(src, "^%s*(.-)%s*$") or ""
	if src == "" or string.sub(src, 1, 1) == "~" or has_scheme(src) then
		return nil
	end
	if string.sub(src, 1, 2) == "//" or string.sub(src, 1, 2) == "\\\\" then
		return nil
	end
	local ext = string.lower(string.match(src, "%.([%w]+)$") or "")
	if not RASTER[ext] then
		return nil
	end
	if M.whole(src) then
		return src
	end
	if not cwd or not M.whole(cwd) then
		return nil
	end
	local sep = if string.sub(cwd, 1, 1) == "/" then "/" else "\\"
	local rel = string.gsub(src, "^%.[\\/]", "")
	return (string.gsub(cwd, "[\\/]+$", "")) .. sep .. rel
end

local function key_of(s: Session, path: string): string
	return `{s.device or "here"}|{s.id}|{path}`
end

local function put(key: string, picture: Picture)
	local now = table.clone(PICTURES:peek())
	now[key] = picture
	PICTURES:set(now)
end

local function next_read()
	while running < LOADS and #waiting > 0 do
		local go = table.remove(waiting, 1) :: () -> ()
		go()
	end
end

export type Read = (target: { chat: string, device: string? }, path: string) -> any

local function provider(session: () -> Session?, read: Read, path_of: (src: string, s: Session) -> string?, here_ok: boolean): Pictures
	local function find(src: string): (Session?, string?)
		local s = session()
		if not s or not s.id then
			return nil, nil
		end
		return s, path_of(src, s)
	end
	local function local_to(s: Session): boolean
		local here = (s :: any).here
		return here_ok and (s.device == nil or s.device == "" or s.device == here)
	end
	local function on_this_mac(s: Session): boolean
		local here = (s :: any).here
		return s.device == nil or s.device == "" or s.device == here
	end
	return {
		resolve = function(src: string): Picture?
			local s, path = find(src)
			if not s or not path then
				return nil
			end
			local here = on_this_mac(s)
			if local_to(s) then
				return { state = "ready", src = path, path = path, here = true }
			end
			local p = PICTURES:get()[key_of(s, path)]
			if not p then
				return { state = "loading", path = path, here = here }
			end
			local out = table.clone(p) :: any
			out.path, out.here = path, here
			return out
		end,
		fetch = function(src: string)
			local s, path = find(src)
			if not s or not path or local_to(s) then
				return
			end
			local key = key_of(s, path)
			local was = PICTURES:peek()[key]
			if was and not (was.state == "failed" and was.retry and ui.now() >= was.retry) then
				return
			end
			local tries = if was then was.tries or 0 else 0
			if not was then
				put(key, { state = "loading" })
			else
				local still = table.clone(was) :: any
				still.retry = nil
				put(key, still)
			end
			local target = { chat = s.id, device = s.device }
			table.insert(waiting, function()
				running += 1
				local function done(picture: Picture)
					running -= 1
					if picture.state == "failed" then
						tries += 1
						picture.tries = tries
						local wait = BACKOFF[tries]
						picture.retry = if wait then ui.now() + wait else nil
					end
					put(key, picture)
					next_read()
				end
				local ok, promise = pcall(read, target, path :: string)
				if not ok or not promise then
					done({ state = "failed", error = if ok then ui.t("chat.reply_images.couldnt_read"):get() else tostring(promise) })
					return
				end
				promise:after(function(got: any)
					if type(got) == "table" and type(got.src) == "string" then
						done({ state = "ready", src = got.src })
					else
						done({ state = "failed", error = ui.t("chat.reply_images.couldnt_read"):get() })
					end
				end, function(err: any)
					done({ state = "failed", error = tostring(err) })
				end)
			end)
			next_read()
		end,
	}
end

function M.for_session(session: () -> Session?, read: Read?): Pictures
	return provider(session, read or M.read, function(src: string, s: Session): string?
		return M.path(src, s.cwd)
	end, false)
end

-- Whether `path` (a whole path) is inside the folder `cwd`, by its words:
-- under it past a separator, with no `.` or `..` step anywhere. (A link
-- inside that leads out is the engine's to refuse: it reads none.)
function M.inside(path: string, cwd: string?): boolean
	if not cwd or not M.whole(cwd) or not M.whole(path) then
		return false
	end
	local function steps(p: string): { string }
		local out = {}
		for step in string.gmatch(p, "[^\\/]+") do
			table.insert(out, step)
		end
		return out
	end
	local own, under = steps(path), steps(cwd)
	-- (A Windows path's drive and steps match whatever their case.)
	local fold = string.sub(cwd, 1, 1) ~= "/"
	if fold ~= (string.sub(path, 1, 1) ~= "/") or #own <= #under then
		return false
	end
	for _, step in own do
		if step == "." or step == ".." then
			return false
		end
	end
	for i, step in under do
		local mine = own[i]
		if if fold then string.lower(mine) ~= string.lower(step) else mine ~= step then
			return false
		end
	end
	return true
end

-- The pictures an agent's steps name (a thought's `![](path)`, the file a
-- Read or a Write named) in the chat `session()` says is open: as a
-- reply's are resolved and read (`files.chat_image`, the engine reading
-- strictly inside the chat's folder, even on this device), and only one
-- inside the chat's folder at all (`inside`): a step never asks for a
-- picture anywhere else on its device.
function M.for_folder(session: () -> Session?, read: Read?): Pictures
	return provider(session, read or M.read, function(src: string, s: Session): string?
		local path = M.path(src, s.cwd)
		return if path and M.inside(path, s.cwd) then path else nil
	end, false)
end

M.read_attachment = function(target: { chat: string, device: string? }, path: string): any
	return ui.call("files.attachment", { target = target, path = path })
end

function M.for_attachments(session: () -> Session?, read: Read?): Pictures
	return provider(session, read or M.read_attachment, function(src: string, _s: Session): string?
		return if src ~= "" then src else nil
	end, true)
end

function M.forget()
	PICTURES:set({})
	running = 0
	waiting = {}
end

return M
