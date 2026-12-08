local class = require 'middleclass'
local skynet = require 'skynet'
local coroutine = require 'skynet.coroutine'
local ioe = require 'ioe'
local tbl_equals = require 'utils.table.equals'
local log = require 'utils.logger'.new()

local cov = class("_ChangeOnValue_LIB")

---
-- 归一化COV选项（实例与设备级COV共用）
-- @tparam table opt COV选项 {float_threshold, ttl, min_ttl_gap, disable}
-- @treturn table 归一化后的选项
---
function cov.static:normalize(opt)
	--- 生成新的选项表，不修改调用方传入的opt
	local n = {
		float_threshold = (opt and opt.float_threshold) or 0.000001,
		try_convert_string = false,
		min_ttl_gap = (opt and opt.min_ttl_gap) or 10,  -- 0.1 seconds
		disable = opt and opt.disable,
	}
	local ttl = opt and tonumber(opt.ttl)
	if ttl and ttl <= 0 then
		ttl = nil
	end
	n.ttl = ttl

	return n
end

---
-- 比较新数据与旧保留值，判断是否变更（应触发发布）
-- @tparam table old_v 旧值，支持两种格式：
--   数组 {value, timestamp, quality}（cov实例retained map）
--   哈希 {value=, timestamp=, quality=}（设备输入镜像）
-- @param value 新值
-- @tparam number timestamp 新时间戳
-- @tparam number quality 新质量标志
-- @tparam table opt 归一化后的COV选项（cov.normalize返回值）
-- @treturn boolean true表示变更（应发布）
---
function cov.static:changed(old_v, value, timestamp, quality, opt)
	local opt = opt or {}
	if not old_v then
		return true
	end

	--- 兼容数组/哈希两种旧值格式
	local old_value, old_ts, old_quality
	if old_v[2] then
		old_value, old_ts, old_quality = old_v[1], old_v[2], old_v[3]
	else
		old_value, old_ts, old_quality = old_v.value, old_v.timestamp, old_v.quality
	end

	if opt.ttl and ((timestamp - (old_ts or 0)) >= opt.ttl) then
		return true
	end
	if old_quality ~= quality then
		return true
	end

	local t = type(value)
	if t == 'number' or (t == 'string' and opt.try_convert_string and tonumber(value)) then
		--- 旧值非数字（或不可转换）时无法做数值比较，视为变更
		local old_num = tonumber(old_value)
		if not old_num then
			return true
		end
		return math.abs(value - old_num) > (opt.float_threshold or 0.000001)
	elseif t == 'string' then
		return value ~= old_value
	elseif t == 'table' then
		--- 保持原语义：完整比较三元（含时间戳）
		return not tbl_equals({old_value, old_ts, old_quality}, {value, timestamp, quality}, true)
	end
	return true
end

function cov:initialize(cb, opt)
	assert(cb)
	local opt = cov:normalize(opt)

	self._cb = cb
	self._opt = opt
	self._retained_map = {}

	self._stop = nil
end

function cov:clean()
	self._retained_map = {}
end

function cov:clean_with_match(mfunc)
	for key, v in pairs(self._retained_map) do
		if mfunc(key) then
			self._retained_map[key] = nil
		end
	end
end

function cov:_handle(key, value, timestamp, quality, cb, nomore)
	assert(nomore==nil)
	assert(key and value and timestamp)
	assert(cb)
	local opt = self._opt
	if opt.disable then
		return cb(key, value, timestamp, quality)
	end

	local t = type(value)
	if t ~= 'number' and t ~= 'string' and t ~= 'table' then
		log.error('Value type error!!!')
		return true
	end

	if cov:changed(self._retained_map[key], value, timestamp, quality, opt) then
		local new_value = {value, timestamp, quality}
		self._retained_map[key] = new_value
		return cb(key, value, timestamp, quality)
	end

	return true
end


function cov:handle(key, value, timestamp, quality, nomore)
	assert(nomore == nil)
	return self:_handle(key, value, timestamp, quality, self._cb)
end

---
-- return the changed data list
-- if fire_cb is true then call the cov handler callback
-- key_cb need return data's key (normally is sn, input, prop) and the offset
--	of data value item in list
--
function cov:handle_batch(datas, fire_cb, key_cb, nomore)
	assert(nomore == nil)
	local ret = {}
	local cb = fire_cb or function(...) return true end
	if key_cb then
		for _, v in ipairs(datas) do
			local key, v_s = key_cb(v)
			if key and v_s then
				-- assert(type(v_s) == 'number')
				if self:_handle(key, v[v_s], v[v_s + 1], v[v_s + 2], cb) then
					ret[#ret + 1] = v
				end
			else
				--- do nothing
			end
		end
	else
		for _, v in ipairs(datas) do
			local key = v[1]..'/'..v[2]
			if self:_handle(key, v[3], v[4], v[5], cb) then
				ret[#ret + 1] = v
			end
		end
	end
	return ret
end

function cov:fire_snapshot(cb)
	local cb = cb or self._cb
	for key, v in pairs(self._retained_map) do
		cb(key, table.unpack(v))
	end
end

function cov:snapshot()
	local ret = {}
	for key, v in pairs(self._retained_map) do
		ret[key] = {table.unpack(v)}
	end
	return ret
end

--- Call this timer function manually if you won't using start/stop method
-- @tparam now number Skynet time in seconds ( float )
-- @tparam cb function  Callback function for fire data out
-- @treturn number Skynet time in seconds ( float )
function cov:timer(now, cb)
	local cb = cb or self._cb
	local opt = self._opt
	local opt_ttl = opt.ttl
	local next_loop = opt_ttl
	-- Loop all inputs
	for key, v in pairs(self._retained_map) do
		-- Get current input next ttl fire time gap
		local tv = v[2]
		local quality = v[3] or 0
		local gap = opt_ttl - math.abs(now - tv)
		-- Fire data if reached the ttl
		if quality == 0 and gap <= 0 then
			v[2] = now
			local r = cb(key, table.unpack(v))	
			if not r then
				--- Currently we skip this update???
				--- v[2] = tv
			end
			self._retained_map[key] = v
		end
		-- return min next time gap
		if quality == 0 and gap > 0 and next_loop > gap then
			next_loop = gap
		end
	end
	--return math.floor(next_loop)
	return next_loop
end

function cov:start(no_param)
	assert(no_param == nil)
	if not self._opt.ttl then
		return
	end

	self._stop = nil
	local min_ttl_gap = self._opt.min_ttl_gap
	skynet.fork(function()
		while not self._stop do
			local gap = self:timer(ioe.time(), self._cb)
			gap = math.floor(gap * 100)
			if gap < min_ttl_gap then
				gap = min_ttl_gap
			end
			skynet.sleep(gap, self)
		end
	end)
end

function cov:stop()
	if not self._stop then
		self._stop = true
		skynet.wakeup(self)
	end
end

return cov
