-- Precise Number Fields: slider params get a number field with up/down arrows (builtin.DoubleSpinBox).
--
-- The game's slider (ScriptParamSliderAndText) is private to ::/gui/main/script_param_util.tl, so it cannot be
-- replaced through the replacement API. Instead, doReplace() (run by ::/gui/main/bootstrap_game.tl before any
-- recipe runs, see precise_number_fields.res.lua) wraps the module's public buildScriptParamCompSimple(). Every caller,
-- the construction menu included, looks it up on the module table at call time, so the wrapper is used everywhere
-- in the game. Params it does not handle are passed on to the original function unchanged.
--
-- A slider param is a list of choices, so the field stays discrete:
--   - the field shows and accepts the number in each choice's label ("12 m", "+5 %", "1,250 t"),
--     so you type in the unit you see,
--   - a typed number snaps to the nearest choice,
--   - the arrows move to the next larger / smaller choice, even if the choices are not evenly spaced;
--     so do the mouse wheel (mouse over the field) and the up / down arrow keys (field has keyboard focus).
-- If a label has no number, or two labels have the same number, the param keeps the game's slider.

local builtin = ug_require "::/gui/main/builtin.lua" as Builtin
local lang_util = ug_require "::/scripts/lang_util.tl" as LangUtil
local react = ug_require "::/gui/main/react.lua" as React
local script_param_util = ug_require "::/gui/main/script_param_util.tl" as ScriptParamUtil

local LOG_PREFIX = "[precise_number_fields] "
local SPIN_MAX_CHOICES = 500 -- labels are formatted on every render; longer lists keep the slider
local UNICODE_MINUS = "\226\136\146" -- U+2212, used by some number formatters
local SCANCODE_UP = 82
local SCANCODE_DOWN = 81
local keyEventLogged = false
local focusWithoutClickLogged = false

-- one log line per param name and outcome, so stdout.txt shows what happened without flooding it
local loggedDecisions : {string : boolean} = {}
local logDecision = function(name : string, message : string)
	local key = tostring(name) .. "|" .. message
	if not loggedDecisions[key] then
		loggedDecisions[key] = true
		print(LOG_PREFIX .. tostring(name) .. ": " .. message)
	end
end

-- ---- copies of private helpers of ::/gui/main/script_param_util.tl (build 40464) ----

local getNumChoices = function(scriptParam : ScriptParamUtil.ParamForUi) : integer
	return scriptParam.numbers ~= nil
			and #scriptParam.numbers
			or (scriptParam.values ~= nil and #scriptParam.values or 0)
end

local findNumberIndex1 = function(numbers : {number}, value : number) : integer
	local index = 1
	local minDistance = math.abs(numbers[1] - value)
	for i = 2, #numbers do
		local distance = math.abs(numbers[i] - value)
		if distance < minDistance then
			minDistance = distance
			index = i
		end
	end
	return index
end

local getValueOfIndex1 = function(scriptParam : ScriptParamUtil.ParamForUi, index : integer) : number
	return scriptParam.numbers ~= nil
			and scriptParam.numbers[index]
			or index
end

local getIndex1OfValue = function(scriptParam : ScriptParamUtil.ParamForUi, value : number) : integer
	return scriptParam.numbers ~= nil
			and findNumberIndex1(scriptParam.numbers, value)
			or (value >= 1 and ((value as integer)) or 1)
end

local formatValue = function(scriptParam : ScriptParamUtil.ParamForUi, value : number) : string
	if scriptParam.formatValueFn ~= nil then
		local formatted = scriptParam.formatValueFn(value)
		if formatted then
			return formatted
		end
	end

	if scriptParam.values ~= nil then
		return scriptParam.values[getIndex1OfValue(scriptParam, value)]
	else
		return lang_util.formatNumber(value, 3)
	end
end

-- ---- reading numbers from labels ----

local localeDecimalSeparator : string = nil

-- "." or ",", as the game formats numbers in the current language
local getLocaleDecimalSeparator = function() : string
	if localeDecimalSeparator == nil then
		local formatted = lang_util.formatNumber(0.5, 3) or ""
		localeDecimalSeparator = formatted:match("%d([.,])%d") or "."
	end
	return localeDecimalSeparator
end

-- Turns "1,250.5" / "1.250,5" / "12,5" / "1.5" into a string tonumber() reads.
-- A single separator with exactly three digits behind it is ambiguous ("1.250"): the language decides.
local normalizeDigits = function(digits : string) : string
	local _, dots = digits:gsub("%.", "")
	local _, commas = digits:gsub(",", "")
	if dots > 0 and commas > 0 then
		local lastDot = digits:find("%.[^.]*$")
		local lastComma = digits:find(",[^,]*$")
		if lastDot > lastComma then
			return (digits:gsub(",", ""))
		end
		return ((digits:gsub("%.", "")):gsub(",", "."))
	end
	if dots + commas == 0 then
		return digits
	end
	local sep = dots > 0 and "." or ","
	local sepPattern = dots > 0 and "%." or ","
	if dots + commas > 1 then
		return (digits:gsub(sepPattern, "")) -- only thousands separators
	end
	local fraction = digits:match(sepPattern .. "(%d*)$") or ""
	if #fraction == 3 and sep ~= getLocaleDecimalSeparator() then
		return (digits:gsub(sepPattern, "")) -- thousands separator
	end
	return (digits:gsub(sepPattern, "."))
end

-- First number in a label, or nil
local parseLabelNumber = function(label : string) : number
	if label == nil then
		return nil
	end
	label = (label:gsub(UNICODE_MINUS, "-"))
	local sign, digits = label:match("([-+]?)(%d[%d.,]*)")
	if digits == nil then
		return nil
	end
	digits = (digits:gsub("[.,]$", "")) -- "5." at the end of a sentence
	local value = tonumber(normalizeDigits(digits))
	if value == nil then
		return nil
	end
	return sign == "-" and -value or value
end

-- The number of each choice's label, or nil (and why) if the param should keep the slider
local makeSpinNumbers = function(scriptParam : ScriptParamUtil.ParamForUi) : {number}, string
	local numChoices = getNumChoices(scriptParam)
	if numChoices < 2 or numChoices > SPIN_MAX_CHOICES then
		return nil, "slider kept, " .. tostring(numChoices) .. " choices"
	end
	local spinNumbers : {number} = {}
	local seen : {number : string} = {}
	for index = 1, numChoices do
		local label = formatValue(scriptParam, getValueOfIndex1(scriptParam, index))
		local number = parseLabelNumber(label)
		if number == nil then
			return nil, "slider kept, label without a number: '" .. tostring(label) .. "'"
		end
		if seen[number] ~= nil then
			return nil, "slider kept, labels with the same number: '" .. seen[number] .. "' and '" .. tostring(label) .. "'"
		end
		seen[number] = tostring(label)
		spinNumbers[index] = number
	end
	return spinNumbers, nil
end

-- min, max and the smallest gap between two choices (the arrow step of the field)
local getSpinRange = function(spinNumbers : {number}) : number, number, number
	local sorted : {number} = {}
	for i, number in ipairs(spinNumbers) do
		sorted[i] = number
	end
	table.sort(sorted)
	local step = math.huge
	for i = 2, #sorted do
		step = math.min(step, sorted[i] - sorted[i - 1])
	end
	return sorted[1], sorted[#sorted], step
end

-- Index of the next larger (direction 1) or smaller (direction -1) choice; index itself if there is none
local findNeighborIndex1 = function(spinNumbers : {number}, index : integer, direction : integer) : integer
	local current = spinNumbers[index]
	local best = index
	for i, number in ipairs(spinNumbers) do
		local isCandidate = direction > 0 and number > current or direction < 0 and number < current
		if isCandidate and (best == index or math.abs(number - current) < math.abs(spinNumbers[best] - current)) then
			best = i
		end
	end
	return best
end

-- ---- the number field ----

local record ScriptParamSpinBoxParam
	scriptParam : ScriptParamUtil.ParamForUi
	spinNumbers : {number}
	currentValue : number
	onValueChange : function(value : number)
end

local ScriptParamSpinBox = react.RegisterRecipe("PreciseNumberFieldsScriptParamSpinBox", function(param : ScriptParamSpinBoxParam) : TreeNodeId
	local scriptParam = param.scriptParam
	local spinNumbers = param.spinNumbers
	local min, max, step = getSpinRange(spinNumbers)
	local epsilon = step * 1e-6

	-- The choice shown. Kept here as well, in case the caller does not pass the new currentValue back;
	-- dropped as soon as the caller's currentValue changes (e.g. a reset).
	local lastCurrentValueRef = react.useRef(nil) as ReactRefT<number>
	local selectedIndexRef = react.useRef(nil) as ReactRefT<integer>
	if lastCurrentValueRef:get() ~= param.currentValue then
		lastCurrentValueRef:set(param.currentValue)
		selectedIndexRef:set(nil)
	end
	local index = selectedIndexRef:get() or getIndex1OfValue(scriptParam, param.currentValue)

	local renderState = react.useState(0) as ReactStateT<integer>
	-- A typed number that snaps to the choice already shown changes no param, so the field would keep
	-- showing the typed text: a new localKey makes the field start over with the shown choice.
	local remountState = react.useState(0) as ReactStateT<integer>
	local counterRef = react.useRef(0) as ReactRefT<integer>
	local nextCounter = function() : integer
		counterRef:set(counterRef:get() + 1)
		return counterRef:get()
	end

	-- Read from refs, not from this render: several wheel ticks or key repeats can arrive before the next render.
	local getCurrentIndex = function() : integer
		return selectedIndexRef:get() or getIndex1OfValue(scriptParam, lastCurrentValueRef:get())
	end

	-- Shows the choice and passes its value on; false if it already is the current one
	local commitIndex = function(newIndex : integer) : boolean
		if newIndex == getCurrentIndex() then
			return false
		end
		selectedIndexRef:set(newIndex)
		renderState:set(nextCounter())
		param.onValueChange(getValueOfIndex1(scriptParam, newIndex))
		return true
	end

	-- direction 1: next larger choice, -1: next smaller choice
	local stepChoice = function(direction : integer)
		commitIndex(findNeighborIndex1(spinNumbers, getCurrentIndex(), direction))
	end

	-- The field can take keyboard focus only while the mouse is over it or after a click on it. Otherwise a window
	-- that hands focus to its first focusable child (e.g. a click on a button of the signal window) puts the field
	-- into edit mode, and WASD types into it instead of moving the camera.
	-- Armed on hover, not on press: the text area takes focus on the press itself, before a state change made
	-- in the press handler has re-rendered the field as focusable.
	local focusArmedState = react.useState(false) as ReactStateT<boolean>
	local clickedRef = react.useRef(false) as ReactRefT<boolean>
	local setFocusArmed = function(armed : boolean)
		if focusArmedState:old() ~= armed then
			focusArmedState:set(armed)
		end
	end
	local disarm = function()
		clickedRef:set(false)
		setFocusArmed(false)
	end

	local mouseType = api.gui.mouse.Event.Type
	-- wheel up: next larger choice; handled, so the surrounding scroll area does not scroll as well
	react.onMouseEvent(function(evt : Gui.Mouse.Event) : boolean
		if evt.type == mouseType.Entered or evt.type == mouseType.Moved then
			setFocusArmed(true)
			return false
		elseif evt.type == mouseType.Pressed or evt.type == mouseType.Released
				or evt.type == mouseType.Clicked or evt.type == mouseType.DoubleClicked then
			clickedRef:set(true)
			setFocusArmed(true)
			return false
		elseif evt.type == mouseType.Exited then
			if not clickedRef:get() then
				setFocusArmed(false)
			end
			return false
		elseif evt.type == mouseType.PressedOutside then
			disarm()
			return false
		end
		if not evt.handled and evt.type == api.gui.mouse.Event.Type.Wheel and evt.yrel ~= 0 then
			stepChoice(evt.yrel > 0 and 1 or -1)
			return true
		end
		return false
	end)

	local onFocusChange = function(hasFocus : boolean)
		if not hasFocus then
			disarm()
		elseif focusArmedState:old() then
			clickedRef:set(true) -- focused while the mouse is over the field: keep it armed after the mouse leaves
		elseif not focusWithoutClickLogged then
			focusWithoutClickLogged = true
			print(LOG_PREFIX .. "number field got focus without a click on it")
		end
	end

	-- Up / down arrow keys while the field has keyboard focus (click one of its arrow buttons). Not in text edit mode:
	-- the text box keeps the arrow keys and applies its own steps only when editing ends. Raw key events, because
	-- input actions (IA_UP_2 / IA_DOWN_2) did not reach the field. Key codes are SDL scancodes, like ESC = 41
	-- in ::/gui/menu/settings_page.tl. Held keys repeat.
	local keyListener = function(evt : Gui.Key.Event) : boolean
		if not keyEventLogged then
			keyEventLogged = true
			print(LOG_PREFIX .. "key events reach the number field (first key: " .. tostring(evt.data:getKey()) .. ")")
		end
		if evt.data.dir ~= api.gui.key.State.Pressed then
			return false
		end
		local key = evt.data:getKey()
		if key == SCANCODE_UP then
			stepChoice(1)
			return true
		elseif key == SCANCODE_DOWN then
			stepChoice(-1)
			return true
		end
		return false
	end

	-- a recipe must return a layout; the Component inside listens for keys
	return builtin.BoxLayout{
		orientation = builtin.type.Orientation.Horizontal,
		children = {
			builtin.Component{
				meta = {
					keyListener = keyListener,
					disableFocusableRecursive = not focusArmedState:old(),
					onFocusChange = onFocusChange,
				},
				layout = builtin.BoxLayout{
					orientation = builtin.type.Orientation.Horizontal,
					children = {
						builtin.DoubleSpinBox{
							meta = {
								class = "font-scale-body",
								localKey = "precise-number-fields-spin-" .. tostring(remountState:old()),
							},
							min = min,
							max = max,
							step = step,
							value = spinNumbers[index],
							onValueChange = function(value : number)
								local currentNumber = spinNumbers[getCurrentIndex()]
								local delta = value - currentNumber

								local changed : boolean
								if math.abs(math.abs(delta) - step) <= epsilon then
									changed = commitIndex(findNeighborIndex1(spinNumbers, getCurrentIndex(), delta > 0 and 1 or -1)) -- arrow button
								else
									changed = commitIndex(findNumberIndex1(spinNumbers, value)) -- typed
								end

								if not changed and math.abs(delta) > epsilon then
									remountState:set(nextCounter())
								end
							end,
							formatter = function(value : number) : string
								local nearest = findNumberIndex1(spinNumbers, value)
								if math.abs(spinNumbers[nearest] - value) <= epsilon then
									return formatValue(scriptParam, getValueOfIndex1(scriptParam, nearest))
								end
								return lang_util.formatNumber(value, 3)
							end,
						},
					},
				},
			},
		},
	}
end)

-- ---- installing ----

local originalBuildScriptParamCompSimple : function(ScriptParamUtil.CompSimpleParam) : TreeNodeId = nil

-- Same result as the original for a non-compact slider param, with the number field in place of the slider
local buildScriptParamCompSimple = function(param : ScriptParamUtil.CompSimpleParam) : TreeNodeId
	local scriptParam = param.scriptParam
	-- compact params open a callout that calls this function again, non-compact
	if param.compact or scriptParam == nil or scriptParam.uiType ~= api.type["enum"].ScriptParamType.Slider then
		return originalBuildScriptParamCompSimple(param)
	end
	if scriptParam.numbers ~= nil and #scriptParam.numbers == 0 then
		scriptParam.numbers = nil
	end

	local ok, spinNumbers, reason = pcall(makeSpinNumbers, scriptParam)
	if not ok then
		logDecision(scriptParam.name, "slider kept, error: " .. tostring(spinNumbers))
		return originalBuildScriptParamCompSimple(param)
	end
	if spinNumbers == nil then
		logDecision(scriptParam.name, reason)
		return originalBuildScriptParamCompSimple(param)
	end
	logDecision(scriptParam.name, "number field, " .. tostring(#spinNumbers) .. " choices")

	local right = ScriptParamSpinBox{
		meta = {
			class = "right-parameters, ui-type-" .. tostring(scriptParam.uiType as integer),
			onAttention = param.onHover,
			tag = "scriptParams.rightParameters." .. tostring(scriptParam.name),
		},
		scriptParam = scriptParam,
		spinNumbers = spinNumbers,
		currentValue = param.currentValue,
		onValueChange = param.onValueChange,
	}
	if param.vertical == nil then
		return right
	end
	return script_param_util.wrap(scriptParam.name, param.vertical, right, param.addSpacer, param.onHover, nil)
end

local precise_number_fields = {}

-- referenced by precise_number_fields.res.lua
precise_number_fields.doReplace = function(__ : ReactReplacementApi)
	if originalBuildScriptParamCompSimple ~= nil then
		return
	end
	originalBuildScriptParamCompSimple = script_param_util.buildScriptParamCompSimple
	script_param_util.buildScriptParamCompSimple = buildScriptParamCompSimple
	print(LOG_PREFIX .. "installed number fields for slider params")
end

return precise_number_fields
