---
-- 设备API模块
--
-- 本模块为应用提供设备管理接口。
-- 设备代表I/O点、通信通道或数据源，
-- 应用可以创建、管理和与之交互。
---

local skynet = require 'skynet'
local ioe = require 'ioe'
local class = require 'middleclass'
local mc = require 'skynet.multicast'
local dc = require 'skynet.datacenter'
local stat_api = require 'app.stat'

---
-- 设备API类
--
-- 表示具有输入、输出和命令的设备实例。
-- 提供数据处理、通信转储和设备管理的方法。
---
local device = class("APP_MGR_DEV_API")

---
-- 启用新的批量更新模式
-- 启用后，输入更新将被批量处理并定期发布，
-- 而不是立即发布，以提高性能。
---
local USE_NEW_BATCH_UPDATE = 1

---
-- 初始化设备实例
-- @param api: 父API对象
-- @param sn: 设备序列号
-- @param props: 设备属性表
--   - name: 设备名称
--   - desc: 设备描述
--   - inputs: 输入定义数组 {name, desc, unit}
--   - outputs: 输出定义数组
--   - commands: 命令定义数组
-- @param guest: 如果为true则表示这是一个访客（只读）设备
-- @param secret: 设备密钥
---
--- 不要直接调用此函数，而是通过api.lua调用
function device:initialize(api, sn, props, guest, secret)
	self._api = api
	self._logger = api._logger
	self._sn = sn
	self._props = props
	self._app_src = api._app_name
	self._secret = secret
	if guest then
		self._app_name = dc.get('DEV_IN_APP', sn) or api._app_name
		self._props = dc.get('DEVICES', sn) or {}
	else
		self._app_name = api._app_name
	end
	self._data_chn = api._data_chn
	self._ctrl_chn = api._ctrl_chn
	self._comm_chn = api._comm_chn
	self._event_chn = api._event_chn
	self._guest = guest

	self._inputs_map = {}
	for _, t in ipairs(props.inputs or {}) do
		assert(self._inputs_map[t.name] == nil, "Duplicated input name ["..t.name.."] found")
		self._inputs_map[t.name] = t
	end
	self._stats = {}

	if not guest then
		dc.set('DEVICES', sn, props)
		dc.set('DEV_IN_APP', sn, self._app_name)
	end

	if USE_NEW_BATCH_UPDATE then
		self._data_cache_map = {}
		self._data_cache_map_token = {}
		--- 本地输入值缓存（dc 中的 INPUT 镜像由此批量刷新，避免每tag一次RPC）
		self._input_values = {}
		self._input_dirty = {}
		skynet.fork(function()
			while not self._close_wait do
				skynet.sleep(300, self._data_cache_map_token)
				--- COV ttl 周期重发（值未变化但超时的点重新发布一次，并刷新镜像时间戳）
				--- 先于 dirty merge 执行，使重发点在本轮即刷入 dc
				if self._cov and self._cov_opt and self._cov_opt.ttl then
					local ttl = self._cov_opt.ttl
					local now = ioe.time()
					for input, props in pairs(self._input_values) do
						for prop, v in pairs(props) do
							if (v.quality or 0) == 0 and (now - (v.timestamp or 0)) >= ttl then
								v.timestamp = now
								self._input_dirty[input] = true
								self:_publish_input(input, prop, v.value, now, v.quality or 0)
							end
						end
					end
				end
				if #self._data_cache_map > 0 then
					skynet.sleep(5) -- 等待更多数据到来
					local data = self._data_cache_map
					self._data_cache_map = {}
					self._data_chn:publish('input_batch', self._app_name, self._sn, data)
				end
				if next(self._input_dirty) then
					local dirty = self._input_dirty
					self._input_dirty = {}
					local values = {}
					for input in pairs(dirty) do
						values[input] = self._input_values[input]
					end
					if not dc.merge then
						if not self._guest then
							dc.set('INPUT', self._sn, values)
						else
							self._logger:warning("skynet is too old, guest device cannot update device snapshot")
						end
					else
						dc.merge('INPUT', self._sn, values)
					end
				end
			end
			skynet.wakeup(self._close_wait)
		end)
	end
end

---
-- 内部清理设备引用
-- 清除所有内部引用以允许垃圾回收
---
function device:_cleanup()
	self._guest = true
	self._app_name = nil
	self._app_src = nil
	self._sn = nil
	self._props = nil
	self._inputs_map = nil
	self._input_values = nil
	self._input_dirty = nil
	self._data_chn = nil
	self._ctrl_chn = nil
	self._comm_chn = nil
	self._api = nil
	self._cov = nil
	self._cov_opt = nil
end

---
-- 清理并从系统中删除设备
-- 停止所有服务，从数据中心删除设备，发布删除事件
---
function device:cleanup()
	if self._guest then
		return
	end
	if USE_NEW_BATCH_UPDATE and self._data_cache_map_token then
		self._close_wait = {}
		-- 唤醒只是标记此令牌将被唤醒
		skynet.wakeup(self._data_cache_map_token)
		skynet.sleep(200, self._close_wait)
	end

	for _, s in ipairs(self._stats) do
		s:cleanup()
	end
	self._stats = {}

	local sn = self._sn
	local props = self._props

	self._api._devices[sn] = nil

	dc.set('DEVICES', sn, nil)
	dc.set('DEV_IN_APP', sn, nil)
	dc.set('INPUT', sn, nil)
	dc.set('OUTPUT', sn, nil)

	self._logger:trace("DELETE DEVICE", self._app_name, sn, props)
	self._data_chn:publish('del_device', self._app_name, sn, props)

	self:_cleanup()
end

---
-- 验证属性名称格式
-- @param name: 属性名称字符串
-- @return: 如果有效返回true（仅包含单词字符和下划线）
---
local function valid_prop_name(name)
	return nil == string.find(name, "[^%w_]")
end

---
-- 修改设备输入、输出和命令
-- 用新定义替换现有定义
-- @param inputs: 输入定义数组 {name, desc, unit}
-- @param outputs: 输出定义数组
-- @param commands: 命令定义数组
-- @return: 成功返回true
---
function device:mod(inputs, outputs, commands)
	assert(not self._guest, "Device permission denied!")
	for _, v in ipairs(inputs or {}) do assert(valid_prop_name(v.name), v.name.." is not valid input name") end
	for _, v in ipairs(outputs or {}) do assert(valid_prop_name(v.name), v.name.." is not valid output name") end
	for _, v in ipairs(commands or {}) do assert(valid_prop_name(v.name), v.name.." is not valid command name") end

	self._props.inputs = inputs or self._props.inputs
	self._props.outputs = outputs or self._props.outputs
	self._props.commands = commands or self._props.commands

	self._inputs_map = {}
	for _, t in ipairs(inputs or {}) do
		self._inputs_map[t.name] = t
	end
	if self._input_values then
		--- 镜像即COV基准，一并清空
		self._input_values = {}
		self._input_dirty = {}
	end
	dc.set('DEVICES', self._sn, self._props)

	self._data_chn:publish('mod_device', self._app_name, self._sn, self._props)
	return true
end

---
-- 向现有设备添加新输入、输出和命令
-- 追加到现有定义而不是替换
-- @param inputs: 要添加的输入定义数组
-- @param outputs: 要添加的输出定义数组
-- @param commands: 要添加的命令定义数组
---
function device:add(inputs, outputs, commands)
	assert(not self._guest, "Device permission denied!")
	for _, v in ipairs(inputs or {}) do assert(valid_prop_name(v.name), v.name.." is not valid input name") end
	for _, v in ipairs(outputs or {}) do assert(valid_prop_name(v.name), v.name.." is not valid output name") end
	for _, v in ipairs(commands or {}) do assert(valid_prop_name(v.name), v.name.." is not valid command name") end

	local org_inputs = self._props.inputs
	for _, v in ipairs(inputs or {}) do
		org_inputs[#org_inputs + 1] = v
	end
	local org_outputs = self._props.outputs
	for _, v in ipairs(outputs or {}) do
		org_outputs[#org_outputs + 1] = v
	end
	local org_commands = self._props.commands
	for _, v in ipairs(commands or {}) do
		org_commands[#org_commands + 1] = v
	end
	self:mod(org_inputs, org_outputs, org_commands)
end

---
-- 从数据中心获取输入属性值
-- @param input: 输入名称
-- @param prop: 属性名称（value、timestamp、quality）
-- @return: value、timestamp、quality，未找到返回nil
---
function device:get_input_prop(input, prop)
	local iv = self._input_values and self._input_values[input]
	local t = iv and iv[prop]
	if not t then
		t = dc.get('INPUT', self._sn, input, prop)
	end
	if t then
		return t.value, t.timestamp, t.quality
	end
end

---
-- 内部方法：将输入值发布到数据通道
-- 如果启用批量模式则使用批量模式，否则立即发布
-- @param input: 输入名称
-- @param prop: 属性名称
-- @param value: 属性值
-- @param timestamp: 值时间戳
-- @param quality: 值质量标志
---
function device:_publish_input(input, prop, value, timestamp, quality)
	assert(timestamp)
	if not USE_NEW_BATCH_UPDATE then
		return self._data_chn:publish('input', self._app_name, self._sn, input, prop, value, timestamp, quality)
	end
	--- 数据触发的新模式
	local cache = self._data_cache_map
	cache[#cache + 1] = { input, prop, value, timestamp, quality }
	--- 仅在缓存从空变为非空时唤醒一次，避免唤醒洪泛导致skynet wakeup_queue O(n^2)排空
	if #cache == 1 then
		skynet.wakeup(self._data_cache_map_token)
	end
end

---
-- 批量设置多个输入属性
-- 接受表格式 {{input, prop, value, timestamp, quality}, ...}
-- 或对象格式 {{input=, prop=, value=, timestamp=, quality=}, ...}
-- @param data_list: 输入的数组数据
-- @return: 成功返回true，失败返回nil和错误信息
---
function device:set_input_prop_batch(data_list)
	local inputs = data_list or {}
	if #inputs == 0 then
		return nil, 'No input data'
	end

	if self._guest then
		assert(self._secret, "Device permission denied!")
		local secret = dc.get("DEVICE_SECRET", self._sn)
		assert(secret, "Device permission denied!")
		assert(secret == self._secret, "Device secret is not correct")
	end

	local now = ioe.time()

	local dropped = 0
	if inputs[1].input then
		local map_inputs = {}
		for _, v in ipairs(inputs) do
			if v.input then
				map_inputs[#map_inputs + 1] = {v.input, v.prop, v.value, v.timestamp or now, v.quality or 0 }
			else
				dropped = dropped + 1
			end
		end
		if dropped > 0 then
			self._logger:warning("Missing input name in batch data, dropped count:"..dropped)
		end
		inputs = map_inputs
	else
		for _, v in ipairs(inputs) do
			if #v > 2 then
				v[4] = v[4] or now
				v[5] = v[5] or 0
			else
				dropped = dropped + 1
			end
		end
		if dropped > 0 then
			self._logger:warning("Invalid batch data item(expected {input, prop, value, ...}), dropped count:"..dropped)
		end
	end

	if not USE_NEW_BATCH_UPDATE then
		--- legacy模式：逐条写dc并发布（不支持设备级COV）
		for _, v in ipairs(inputs) do
			dc.set('INPUT', self._sn, v[1], v[2], {value=v[3], timestamp=v[4], quality=v[5]})
			self:_publish_input(v[1], v[2], v[3], v[4], v[5])
		end
		return true
	end

	--- 逐条更新本地镜像并做COV比较（镜像即旧值基准），仅变更数据进入发布链路
	local changed = {}
	for _, v in ipairs(inputs) do
		local input, prop, value, timestamp, quality = v[1], v[2], v[3], v[4], v[5]

		--- 拦截非法值类型（与cov:_handle一致，仅number/string/table有效）
		local t = type(value)
		if t == 'number' or t == 'string' or t == 'table' then
			local iv = self._input_values[input]
			if not iv then
				iv = {}
				self._input_values[input] = iv
			end

			local is_changed = true
			local old = iv[prop]
			if self._cov then
				is_changed = self._cov:changed(old, value, timestamp, quality, self._cov_opt)
			end

			if old then
				--- 复用旧镜像表（避免每点新分配20万表/轮触发GC尖峰）
				--- dc快照(merge)引用同一张表，原地改写后快照内容仍为当前值，语义安全
				old.value = value
				old.timestamp = timestamp
				old.quality = quality
			else
				iv[prop] = {value=value, timestamp=timestamp, quality=quality}
			end

			if is_changed then
				self._input_dirty[input] = true
				changed[#changed + 1] = v
			end
		else
			self._logger:warning("Invalid value type "..t.." for "..self._sn.."/"..tostring(input).."/"..tostring(prop)..", skipped")
		end
	end

	if #changed == 0 then
		return true
	end

	-- 将变更数据复制到缓存映射中然后唤醒data_cache_map_token
	local cache = self._data_cache_map
	for _, v in ipairs(changed) do
		cache[#cache + 1] = v
	end
	skynet.wakeup(self._data_cache_map_token)
	-- TODO: 我们应该在这里sleep吗？

	return true
end

---
-- 设置单个输入属性值
-- 验证输入名称并根据输入定义执行类型转换
-- @param input: 输入名称
-- @param prop: 属性名称（通常为'value'）
-- @param value: 属性值
-- @param timestamp: 可选时间戳（默认为当前时间）
-- @param quality: 可选质量标志（默认为0）
-- @return: 成功返回true，失败返回nil和错误信息
---
function device:set_input_prop(input, prop, value, timestamp, quality)
	assert(input and prop and (value ~= nil), "Input/Prop/Value are required as not nil value")
	if self._guest then
		assert(self._secret, "Device permission denied!")
		local secret = dc.get("DEVICE_SECRET", self._sn)
		assert(secret, "Device permission denied!")
		assert(secret == self._secret, "Device secret is not correct")
	end

	local value = value
	if type(value) == 'boolean' then
		value = value and 1 or 0
	end

	local it = self._inputs_map[input]
	if not it then
		return nil, "Property "..input.." does not exist in device "..self._sn
	else
		if prop == 'value' then
			if it.vt == 'int' then
				value = math.floor(tonumber(value))
			elseif it.vt == 'string' then
				value = tostring(value)
			else
				value = tonumber(value)
			end
		end
	end
	if not value then
		return nil, "Invalid value"
	end

	local timestamp = timestamp or ioe.time()
	local quality = quality or 0

	if USE_NEW_BATCH_UPDATE then
		--- 写入本地缓存，由fork协程批量MERGE到dc（避免每tag一次RPC）
		local iv = self._input_values[input]
		if not iv then
			iv = {}
			self._input_values[input] = iv
		end

		--- COV: 覆盖前的本地镜像旧值即为变更比较基准（无需独立retained缓存）
		local changed = true
		if self._cov then
			changed = self._cov:changed(iv[prop], value, timestamp, quality, self._cov_opt)
		end

		iv[prop] = {value=value, timestamp=timestamp, quality=quality}

		if changed then
			--- 标记dc镜像刷新（变更数据同时进入发布缓存，由其唤醒刷新协程）
			self._input_dirty[input] = true
			self:_publish_input(input, prop, value, timestamp, quality)
		end
	else
		dc.set('INPUT', self._sn, input, prop, {value=value, timestamp=timestamp, quality=quality})
		--- legacy模式不支持设备级COV
		self:_publish_input(input, prop, value, timestamp, quality)
	end
	return true
end

---
-- 设置带紧急标志的输入属性值
-- 在设置值之前发布紧急事件
-- @param input: 输入名称
-- @param prop: 属性名称
-- @param value: 属性值
-- @param timestamp: 可选时间戳
-- @param quality: 可选质量标志
-- @return: 成功返回true，失败返回nil和错误信息
---
function device:set_input_prop_emergency(input, prop, value, timestamp, quality)
	assert(input and prop and value, "Input/Prop/Value are required as not nil value")
	if self._guest then
		assert(self._secret, "Device permission denied!")
		local secret = dc.get("DEVICE_SECRET", self._sn)
		assert(secret, "Device permission denied!")
		assert(secret == self._secret, "Device secret is not correct")
	end

	local value = value
	local it = self._inputs_map[input]
	if not it then
		return nil, "Property "..input.." does not exist in device "..self._sn
	else
		if prop == 'value' then
			if it.vt == 'int' then
				value = math.floor(tonumber(value))
			elseif it.vt == 'string' then
				value = tostring(value)
			else
				value = tonumber(value)
			end
		end
	end
	if not value then
		return nil, "Invalid value"
	end

	local timestamp = timestamp or ioe.time()
	local quality = quality or 0

	self._data_chn:publish('input_em', self._app_name, self._sn, input, prop, value, timestamp, quality)

	return self:set_input_prop(input, prop, value, timestamp, quality)
end

---
-- 从数据中心获取输出属性值
-- @param output: 输出名称
-- @param prop: 属性名称
-- @return: value、timestamp
---
function device:get_output_prop(output, prop)
	local t = dc.get('OUTPUT', self._sn, output, prop)
	return t.value, t.timestamp
end

---
-- 设置输出属性值
-- 发布到控制通道供应用处理
-- @param output: 输出名称
-- @param prop: 属性名称
-- @param value: 属性值
-- @param timestamp: 可选时间戳
-- @param priv: 用于结果关联的可选私有数据
-- @return: 成功返回true，失败返回nil和错误信息
---
function device:set_output_prop(output, prop, value, timestamp, priv)
	local priv = priv or '__NO_RESULT__CALL__'
	for _, v in ipairs(self._props.outputs or {}) do
		if v.name == output then
			local timestamp = timestamp or ioe.time()
			dc.set('OUTPUT', self._sn, output, prop, {value=value, timestamp=timestamp})
			self._ctrl_chn:publish('output', self._app_src, self._app_name, self._sn, output, prop, value, timestamp, priv)
			return true
		end
	end
	return nil, "Output property "..output.." does not exist in device "..self._sn
end

---
-- 向设备发送命令
-- 发布到控制通道供应用处理
-- @param command: 命令名称
-- @param param: 命令参数
-- @param priv: 用于结果关联的可选私有数据
-- @return: 成功返回true，失败返回nil和错误信息
---
function device:send_command(command, param, priv)
	local priv = priv or '__NO_RESULT__CALL__'
	for _, v in ipairs(self._props.commands or {}) do
		if v.name == command then
			self._ctrl_chn:publish("command", self._app_src, self._app_name, self._sn, command, param, priv)
			return true
		end
	end
	return nil, "Command "..command.." does not exist in device "..self._sn
end

---
-- 获取设备序列号
-- @return: 设备序列号字符串
---
function device:sn()
	return self._sn
end

---
-- 获取创建此设备的应用实例名称
-- @return: 应用名称
---
function device:app_name()
	return self._app_name
end

---
-- 获取设备属性表
-- @return: 包含设备元数据、输入、输出、命令的表
---
function device:list_props()
	return self._props
end

---
-- 合并输入值视图：本地缓存覆盖dc镜像（本地缓存值总是最新）
-- @return: {input = {prop = {value, timestamp, quality}}}
---
function device:_merged_input_values()
	local dc_vals = dc.get('INPUT', self._sn) or {}
	local local_vals = self._input_values
	if not local_vals or next(local_vals) == nil then
		return dc_vals
	end
	local merged = {}
	for input, props in pairs(dc_vals) do
		merged[input] = props
	end
	for input, props in pairs(local_vals) do
		merged[input] = props
	end
	return merged
end

---
-- 列出所有输入值并传递给回调
-- @param data_cb: 回调函数(input, prop, value, timestamp, quality)
---
function device:list_inputs(data_cb)
	local inputs = self._props.inputs or {}
	local input_vals = self:_merged_input_values()
	for _, v in ipairs(inputs) do
		for prop, val in pairs(input_vals[v.name] or {}) do
			data_cb(v.name, prop, val.value, val.timestamp, val.quality)
		end
	end
end

---
-- 为输入配置值变化（COV）监控
-- 启用后，仅发布实际发生变化的输入值
-- 设备级COV直接复用 _input_values 本地镜像作为旧值基准（无需独立的retained缓存），
-- 比较逻辑复用 cov.changed，ttl 周期重发由 fork 协程处理
-- @param opt: COV选项表，nil表示禁用
---
function device:cov(opt)
	assert(not self._guest, "Device permission denied!")
	if not opt then
		self._cov = nil
		self._cov_opt = nil
	else
		local COV = require 'cov'
		self._cov = COV
		self._cov_opt = COV:normalize(opt)
	end
end

---
-- 获取此设备的所有输入数据
-- @return: 输入值表（本地缓存覆盖dc镜像）
---
function device:data()
	return self:_merged_input_values()
end

---
-- 将所有输入数据刷新到数据通道
-- 强制立即发布所有当前输入值
---
function device:flush_data()
	assert(not self._guest, "Device permission denied!")
	return self:list_inputs(function(input, prop, value, timestamp, quality)
		self._data_chn:publish('input', self._app_name, self._sn, input, prop, value, timestamp, quality)
	end)
end

---
-- 将通信数据转储到通信通道
-- @param dir: 方向（send/recv）
-- @param ...: 通信数据
-- @return: 发布结果
---
function device:dump_comm(dir, ...)
	assert(not self._guest, "Device permission denied!")
	return self._comm_chn:publish(self._app_name, self._sn, dir, ioe.time(), ...)
end

---
-- 为此设备触发事件
-- @param level: 事件严重性级别
-- @param type_: 事件类型字符串
-- @param info: 事件描述
-- @param data: 可选的事件数据表
-- @param timestamp: 可选的事件时间戳
-- @return: 事件触发结果
---
function device:fire_event(level, type_, info, data, timestamp)
	assert(not self._guest, "Device permission denied!")
	return self._api:_fire_event(self._sn, level, type_, info, data, timestamp)
end

---
-- 为此设备创建统计计数器
-- @param name: 统计名称（例如packets_in、bytes_out）
-- @return: 统计对象
---
function device:stat(name)
	-- assert(not self._guest, "Device permission denied!")
	-- Find exits stat object
	for _, s in ipairs(self._stats) do
		if s:stat_name() == name then
			return s
		end
	end
	-- Create new stat object
	local stat = stat_api:new(self._api, self._sn, name, self._guest)
	self._stats[#self._stats + 1] = stat
	return stat
end

---
-- 使用密钥与其他应用共享此设备
-- 拥有正确密钥的应用可以向此设备写入输入值
-- @param secret: 密钥字符串，nil表示禁用共享
---
function device:share(secret)
	self._secret = secret
	dc.set('DEVICE_SECRET', self._secret)
end

return device
