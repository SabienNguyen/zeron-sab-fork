-- What a chat's composer offers as `@`, `/` and `$` are typed, for whichever composer shows that chat (the chat page's, a side chat's): the files of where it work

local files = require("@app/screens/files/api")
local sessions = require("@account/sessions")
local Carried = require("@app/screens/chat/carried")
local ChatLinks = require("@app/screens/chat/chat_links")
local locale = require("@ds/locale")
local route = require("@app/screens/shell/route")
local mentions = require("@ds/composer_mentions")
local Draft = require("@ds/draft_text")
local prefs = require("@app/screens/settings/prefs")
local Invocations = require("@app/screens/chat/invocations")
local store = require("@app/screens/chat/store")
local ZeronCommands = require("@app/screens/chat/zeron_commands")

local M = {}

function M.agent_of(chosen: string?, session: any): string?
	if chosen then
		for _, m in store.catalog:get().models do
			if m.value == chosen then
				return m.harness
			end
		end
	end
	if type(session) == "table" and type(session.agent) == "string" and session.agent ~= "" then
		return session.agent
	end
	return nil
end

-- How long an agent and a place stay chosen before their `/` and `$` list
-- is read ahead (Zeron's composer.rs `SLASH_PREWARM_DELAY`).
local PREFETCH_MS = 250

-- Whether `target`'s device is one of yours out of reach now (the host
-- says so), as a turn's line judges it: nothing there to ask.
local function unreachable(target: Invocations.Target): boolean
	local now = sessions.now:get()
	local device = target.device
	if not device or device == "" or device == now.here then
		return false
	end
	for _, d in now.devices or {} do
		if d.id == device then
			return d.online == false
		end
	end
	return false
end

export type Bind = {
	key: string,
	text: State<string>,
	agent: () -> string?,
	target: () -> Invocations.Target?,
	files: () -> any?,
	in_chat: () -> boolean,
	run: (name: string) -> (),
	cargo: (() -> { any })?,
	chat: (() -> string?)?,
}

local SECTIONS = {
	{ id = "files", key = "chat.composer.mention_sections.files" },
	{ id = "chats", key = "chat.composer.mention_sections.chats" },
	{ id = "attachments", key = "chat.composer.mention_sections.attachments" },
}

local function word(name: string): string
	local w = string.gsub(string.gsub(name, "[^%w%._:%-]+", "-"), "^%-+", "")
	w = string.gsub(w, "%-+$", "")
	return if w ~= "" then w else "item"
end

function M.bind(b: Bind): { [string]: any }
	local sources = ui.state(`{b.key}_mentions`, { ["/"] = {}, ["$"] = {} } :: any)
	local function invocation_key(): string?
		return Invocations.key(b.agent(), b.target())
	end
	local function chats(): { any }
		local here = if b.chat then b.chat() else nil
		local now = sessions.now:get()
		local names: { [string]: string } = {}
		for _, p in now.projects or {} do
			names[p.id] = p.name
		end
		local out = {}
		for _, c in now.chats or {} do
			if c.id ~= here and ChatLinks.valid(c.id) then
				local title = ChatLinks.title(c.title)
				table.insert(out, {
					section = "chats",
					value = word(title),
					label = title,
					side = if type(c.updated) == "number" then locale.ago_short(os.time() - c.updated) else nil,
					detail = if c.project then names[c.project] else nil,
					tile = if c.project and names[c.project]
						then (function(): any
							local l: any = route.look(c.project) or { hue = route.hue(c.project) }
							return { label = names[c.project], hue = l.hue, src = l.src, emoji = l.emoji, project = c.project }
						end)()
						else nil,
					icon = "side-chat",
					link = ChatLinks.link(title, c.id),
				})
			end
		end
		return out
	end
	local function attachments(): { any }
		local out = {}
		local carried: { any } = if b.cargo then b.cargo() else {}
		for _, item in carried do
			local name = Carried.label(item)
			local link = Carried.mention(item)
			if name and link then
				local what, icon = Carried.kind(item)
				local chip_name = Carried.mention_name(item) or name
				table.insert(out, {
					section = "attachments",
					value = word(name),
					label = name,
					chip_label = chip_name,
					detail = ui.t(`chat.composer.attachment_kind.{what}`):get(),
					icon = icon,
					file_icon = if what == "file" then name else nil,
					link = link,
					cargo_id = item.id,
					mention = item.mention,
					attachment_kind = what,
				})
			end
		end
		return out
	end
	local at_typed = ui.computed(function(): boolean
		return Draft.holds(b.text, "@")
	end)
	local lists = ui.computed(function(): any
		local given = table.clone(sources:get())
		local at = {}
		for _, f in given["@"] or {} do
			local item = table.clone(f)
			item.section = "files"
			table.insert(at, item)
		end
		if at_typed:get() then
			for _, c in chats() do
				table.insert(at, c)
			end
		end
		for _, a in attachments() do
			table.insert(at, a)
		end
		given["@"] = at
		local catalog = Invocations.catalog(invocation_key())
		given["/"] = Invocations.items(catalog, "command")
		given["$"] = Invocations.items(catalog, "skill")
		if b.agent() == nil then
			given["/"] = {}
		elseif given["/"] == nil then
			return given
		end
		local slash = table.clone(given["/"] or {})
		local taken: { [string]: boolean } = {}
		for _, c in slash do
			taken[c.value] = true
		end
		if not prefs.completion(b.agent()).separate then
			for _, skill in given["$"] or {} do
				table.insert(slash, skill)
			end
		end
		for _, row in ZeronCommands.rows(taken, b.in_chat()) do
			table.insert(slash, row)
		end
		given["/"] = slash
		return given
	end)
	local invocations_open = ui.state(`{b.key}_invocations_open`, nil :: string?)
	ui.effect(function()
		local t = Draft.end_token(b.text)
		local wanted = t ~= nil and (t.trigger == "/" or (t.trigger == "$" and prefs.completion(b.agent()).dollar))
		local key = if wanted then invocation_key() else nil
		if key == invocations_open:peek() then
			return
		end
		invocations_open:set(key)
		local harness, target = b.agent(), b.target()
		if key and harness and target then
			Invocations.load(harness, target)
		end
	end)
	-- The agent's list read ahead, so the first `/` or `$` opens on it rather
	-- than on loading rows (Zeron's composer.rs `prewarm_slash`): once
	-- an agent and a place have stayed chosen a moment (another chosen
	-- meanwhile, the wait starts again), unless it's kept already or the
	-- place's device is out of reach. A `/` typed first reads it itself; this
	-- one then finds it on its way (`Invocations.load` reads once at a time).
	-- (By its key alone: a chat's session changes as it streams, and each
	-- change mustn't start the wait again.)
	local ahead = ui.computed(function(): string?
		local target = b.target()
		if not target or unreachable(target) then
			return nil
		end
		return invocation_key()
	end)
	ui.effect(function()
		local key = ahead:get()
		if not key then
			return
		end
		-- (The wait belongs to this run: another agent or place stops it.)
		ui.after(PREFETCH_MS, function()
			local harness, target = b.agent(), b.target()
			if harness and target and Invocations.key(harness, target) == key and Invocations.kept(key) == nil then
				Invocations.load(harness, target)
			end
		end)
	end)
	local searched = ui.state(`{b.key}_mention_searched`, nil :: string?)
	ui.effect(function()
		local t = Draft.end_token(b.text)
		if not t or t.trigger ~= "@" then
			return
		end
		local target: any = b.files()
		if not target then
			return
		end
		local key = `{target.device or ""}:{target.chat or target.space or ""}:{t.query}`
		if key == searched:peek() then
			return
		end
		ui.after(120, function()
			searched:set(key)
			files.search(target, t.query):after(function(found: any)
				if searched:peek() ~= key then
					return
				end
				local items = {}
				for _, f in found or {} do
					local name = string.match(f.path, "([^/]+)/?$") or f.path
					local folder = string.match(f.path, "^(.*)/[^/]+/?$")
					table.insert(items, {
						value = f.path,
						label = name,
						detail = folder,
						file = not f.dir,
						dir = f.dir,
						link = require("@app/screens/chat/shared").file_link(f.path, f.dir),
					})
				end
				sources:set { ["@"] = items, ["/"] = {}, ["$"] = {} }
			end, function()
				sources:set { ["@"] = {}, ["/"] = {}, ["$"] = {} }
			end)
		end)
	end)
	local sections = {}
	for _, s in SECTIONS do
		table.insert(sections, { id = s.id, label = ui.t(s.key) })
	end
	return {
		lists = lists,
		sections = { ["@"] = sections },
		on_mention = function(item: any, trigger: string, token: string)
			if item.zeron then
				b.run(item.zeron)
			elseif trigger == "@" then
				Invocations.remember(item, trigger, token)
			else
				Invocations.remember(item, trigger)
			end
		end,
		enabled = function(trigger: string): boolean
			if trigger == "$" then
				return prefs.completion(b.agent()).dollar
			end
			return true
		end,
		empty = setmetatable({}, {
			__index = function(_, trigger: string): string?
				if trigger == "/" and not prefs.completion(b.agent()).separate then
					return ui.t("chat.composer.commands_or_skills"):get()
				end
				return nil
			end,
		}) :: any,
		command_of = function(draft: string): string?
			return ZeronCommands.of_text(draft, (lists:peek() or {})["/"] or {})
		end,
	}
end

return M
