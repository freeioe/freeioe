---
-- 设备输入数据镜像工具
--
-- 供订阅设备数据的应用使用，处理"快照基线 + 订阅增量"两条数据通路的合并：
-- 1. 先订阅设备数据通道（subscribe 是同步操作，返回后增量数据已保证送达）
-- 2. 调用 snapshot() 取 dc 镜像作为基线（镜像由设备属主批量刷新，延迟 ≤350ms）
-- 3. 之后收到的 on_input / on_input_batch 数据用 apply / apply_batch 合并
--
-- 合并规则：以 timestamp 大者为准（last-write-wins），因此快照与增量流的
-- 重叠、重复、乱序都是无害的，不需要额外的去重或缓冲逻辑。
---

local dc = require 'skynet.datacenter'

local mirror = {}

---
-- 获取某设备的输入数据基线快照
-- @tparam string sn 设备序列号
-- @treturn table {input = {prop = {value, timestamp, quality}}}
---
function mirror.snapshot(sn)
	return dc.get('INPUT', sn) or {}
end

---
-- 将单条输入数据合并进镜像（timestamp 新者胜）
-- @tparam table vals 镜像表（snapshot 返回值或自建表）
-- @tparam string input 输入名称
-- @tparam string prop 属性名称
-- @param value 值
-- @tparam number timestamp 时间戳
-- @tparam number quality 质量标志
-- @treturn table vals（便于链式调用）
---
function mirror.apply(vals, input, prop, value, timestamp, quality)
	local iv = vals[input]
	if not iv then
		iv = {}
		vals[input] = iv
	end
	local old = iv[prop]
	if not old or (timestamp or 0) >= (old.timestamp or 0) then
		iv[prop] = {value = value, timestamp = timestamp, quality = quality}
	end
	return vals
end

---
-- 将 on_input_batch 的数据合并进镜像
-- 数据格式与 input_batch 消息一致：{{input, prop, value, timestamp, quality}, ...}
-- @tparam table vals 镜像表
-- @treturn table vals（便于链式调用）
---
function mirror.apply_batch(vals, datas)
	for _, data in ipairs(datas) do
		mirror.apply(vals, data[1], data[2], data[3], data[4], data[5])
	end
	return vals
end

return mirror
