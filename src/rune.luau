--!strict
local plugin = require("@opencode/plugin")
local ui = require("@opencode/ui")

local TICK_SECONDS = 30
local TITLE = "Claude usage"
local RPC = "/api/rpc/claude-usage/"
local UPDATED = "rpc.claude-usage.updated"

local WINDOWS: { [string]: { short: string, name: string } } = {
    five_hour = { short = "5h", name = "5-hour" },
    seven_day = { short = "7d", name = "Weekly" },
}

-- Ascending thresholds: the last one a percentage reaches wins.
local SEVERITIES: { { at: number, tone: Tone } } = {
    { at = 70, tone = "warning" },
    { at = 85, tone = "danger" },
}

type Window = { kind: string, percent: number, resetsAt: string? }
type UsageError = { reason: string, message: string }
type Snapshot =
    { status: "loading" }
    | { status: "ok", windows: { Window }, fetchedAt: number, staleAt: number, error: UsageError? }
    | { status: "unavailable", error: UsageError, fetchedAt: number }

local function severity(percent: number): Tone?
    local tone: Tone? = nil
    for _, step in SEVERITIES do
        if percent >= step.at then
            tone = step.tone
        end
    end
    return tone
end

local function formatPercent(percent: number): string
    return `{math.round(percent)}%`
end

local function formatAge(fetchedAt: number, now: number): string
    local minutes = math.floor((now - fetchedAt) / 60000)
    if minutes < 1 then
        return "just now"
    elseif minutes < 60 then
        return `{minutes}m ago`
    end
    return `{minutes // 60}h ago`
end

-- Milliseconds since the Unix epoch for an RFC 3339 timestamp, or nil when it does not parse.
local function parseTimestamp(text: string): number?
    local year, month, day, hour, minute, second, fraction, sign, offsetHours, offsetMinutes =
        string.match(text, "^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)%.?(%d*)([Z+-]?)(%d*):?(%d*)$")
    if not year then
        return nil
    end
    local y, m, d = tonumber(year) :: number, tonumber(month) :: number, tonumber(day) :: number
    -- Days from civil, for the proleptic Gregorian calendar.
    local shifted = if m <= 2 then y - 1 else y
    local era = shifted // 400
    local yearOfEra = shifted - era * 400
    local dayOfYear = (153 * (if m > 2 then m - 3 else m + 9) + 2) // 5 + d - 1
    local dayOfEra = yearOfEra * 365 + yearOfEra // 4 - yearOfEra // 100 + dayOfYear
    local days = era * 146097 + dayOfEra - 719468
    local seconds = days * 86400 + (tonumber(hour) :: number) * 3600 + (tonumber(minute) :: number) * 60 + (tonumber(second) :: number)
    local offset = ((tonumber(offsetHours or "") or 0) * 60 + (tonumber(offsetMinutes or "") or 0)) * 60
    if sign == "+" then
        seconds -= offset
    elseif sign == "-" then
        seconds += offset
    end
    local millis = (tonumber("0." .. (fraction or "")) or 0) * 1000
    return seconds * 1000 + math.floor(millis)
end

local function formatReset(resetsAt: string?, now: number): string
    local at = if resetsAt then parseTimestamp(resetsAt) else nil
    if not at then
        return ""
    end
    local minutes = math.ceil((at - now) / 60000)
    if minutes <= 0 then
        return ""
    elseif minutes < 60 then
        return `{minutes}m`
    end
    local hours = minutes // 60
    if hours >= 24 then
        local days, rest = hours // 24, hours % 24
        return if rest > 0 then `{days}d {rest}h` else `{days}d`
    end
    local rest = minutes % 60
    return if rest > 0 then `{hours}h {rest}m` else `{hours}h`
end

local function view(snapshot: Snapshot): ComposerPillView?
    if snapshot.status == "loading" then
        return nil
    elseif snapshot.status == "unavailable" then
        return { label = `Claude {snapshot.error.reason}`, icon = "warning", tone = "warning", title = TITLE }
    end
    local labels: { string }, worst = {}, 0
    for _, window in snapshot.windows do
        worst = math.max(worst, window.percent)
        table.insert(labels, `{WINDOWS[window.kind].short} {formatPercent(window.percent)}`)
    end
    return { label = table.concat(labels, " · "), icon = "status", tone = severity(worst), title = TITLE }
end

local function menu(snapshot: Snapshot, now: number, refresh: () -> ()): { ComposerPillRow }
    if snapshot.status == "loading" then
        return {}
    elseif snapshot.status == "unavailable" then
        return { { id = "status", label = snapshot.error.message, icon = "refresh", detail = "Refresh", run = refresh } }
    end

    local rows: { ComposerPillRow } = {}
    for _, window in snapshot.windows do
        local reset = formatReset(window.resetsAt, now)
        local percent = formatPercent(window.percent)
        table.insert(rows, {
            id = window.kind,
            label = WINDOWS[window.kind].name,
            icon = "status",
            tone = severity(window.percent) or "success",
            detail = if reset ~= "" then `{percent} · resets in {reset}` else percent,
        })
    end
    local stale = if now >= snapshot.staleAt then snapshot.error else nil
    table.insert(rows, {
        id = "updated",
        label = if stale then stale.message else `Updated {formatAge(snapshot.fetchedAt, now)}`,
        icon = "refresh",
        detail = "Refresh",
        run = refresh,
    })
    return rows
end

local function renderRow(menuView: View, row: ComposerPillRow): UiNode
    local children = {
        ui.icon(row.icon or "status", { size = 14, tone = row.tone }),
        ui.text(row.label, { grow = 1, truncate = true }),
    }
    if row.detail then
        table.insert(children, ui.text(row.detail, { color = "text-weak", noWrap = true }))
    end
    local run = row.run
    if not run then
        return ui.row({ key = row.id, gap = 8, align = "center", px = 8, py = 6 }, children)
    end
    return ui.row({
        key = row.id,
        gap = 8,
        align = "center",
        px = 8,
        py = 6,
        radius = 6,
        role = "button",
        label = row.label,
        focusable = true,
        hover = "surface-hover",
        press = "surface-press",
        onPress = menuView:Handler(function()
            run()
        end),
    }, children)
end

local function renderMenu(menuView: View, rows: { ComposerPillRow }): UiNode
    local children = { ui.text(TITLE, { role = "heading", weight = "semibold", px = 8, pt = 4, pb = 2 }) }
    for _, row in rows do
        table.insert(children, renderRow(menuView, row))
    end
    return ui.col({ gap = 2 }, children)
end

return plugin.defineWindow(function(ctx)
    local server = ctx:GetService("Server")
    local system = ctx:GetService("System")
    local toast = ctx:GetService("Toast")
    local composer = ctx:GetService("Composer")

    local snapshot: Snapshot = { status = "loading" }
    local changed = ctx:CreateSignal()

    local function set(next: Snapshot)
        snapshot = next
        changed:Fire()
    end

    -- The RPC route is a POST whose body is an object; the server ignores the extra key and an empty Luau table may not encode as an object.
    local function call(method: string, directory: string): Snapshot?
        local path = `{RPC}{method}?location%5Bdirectory%5D={server:EncodeUri(directory)}`
        local response = server:RequestAsync("POST", path, { client = "rune" })
        local output = if response.ok and response.json then response.json.output else nil
        return output
    end

    local function load(directory: string)
        if directory == "" then
            return
        end
        local result = call("get", directory)
        if result then
            set(result)
        end
    end

    local function refresh(directory: string)
        task.spawn(function()
            local result = call("refresh", directory)
            if result then
                set(result)
            else
                toast:Error("Could not refresh Claude usage")
            end
        end)
    end

    -- The poller is shared across locations, so the last directory a pill saw is as good as any.
    local directory = if composer:Active() then composer:Directory() else ""

    task.spawn(load, directory)
    task.spawn(function()
        while true do
            task.wait(TICK_SECONDS)
            changed:Fire()
            load(directory)
        end
    end)
    server:OnEvent(UPDATED):Connect(function(event)
        set(event.data)
    end)

    ctx:AddComposerPill({
        id = "usage",
        show = function(props)
            if directory == "" then
                directory = props.directory
                task.spawn(load, directory)
            end
            return view(snapshot)
        end,
        renderMenu = function(menuView, props)
            return renderMenu(menuView, menu(snapshot, system:Now(), function()
                refresh(props.directory)
            end))
        end,
    })
    ctx:AddCommand({
        id = "refresh",
        title = "Refresh Claude usage",
        keywords = "claude usage limits quota",
        run = function()
            refresh(if directory ~= "" then directory else composer:Directory())
        end,
    })
end)
