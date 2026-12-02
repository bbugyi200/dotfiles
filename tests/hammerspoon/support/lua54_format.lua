local M = {}

local original_format = nil
local integer_conversions = {
	c = true,
	d = true,
	i = true,
	o = true,
	u = true,
	x = true,
	X = true,
}
local all_conversions = "cdiouxXeEfgGaAqs"

local function check_integer_arguments(format, arguments)
	local argument_index = 0
	local index = 1
	while index <= #format do
		if format:sub(index, index) ~= "%" then
			index = index + 1
		elseif format:sub(index + 1, index + 1) == "%" then
			index = index + 2
		else
			local directive_index = index + 1
			while directive_index <= #format do
				local character = format:sub(directive_index, directive_index)
				if character == "*" then
					argument_index = argument_index + 1
				elseif all_conversions:find(character, 1, true) then
					argument_index = argument_index + 1
					if integer_conversions[character] then
						local value = arguments[argument_index]
						if
							type(value) == "number"
							and value == value
							and value ~= math.huge
							and value ~= -math.huge
							and value ~= math.floor(value)
						then
							error(
								"bad argument #"
									.. (argument_index + 1)
									.. " to 'format' (number has no integer representation)",
								2
							)
						end
					end
					index = directive_index + 1
					break
				end
				directive_index = directive_index + 1
			end
			if directive_index > #format then
				index = #format + 1
			end
		end
	end
end

function M.install()
	if original_format ~= nil then
		return
	end
	original_format = string.format
	string.format = function(format, ...)
		local arguments = { n = select("#", ...), ... }
		check_integer_arguments(format, arguments)
		return original_format(format, ...)
	end
end

function M.restore()
	if original_format ~= nil then
		string.format = original_format
		original_format = nil
	end
end

return M
