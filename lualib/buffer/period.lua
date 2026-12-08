local class = require 'middleclass'
local skynet = require 'skynet'
local log = require 'utils.logger'.new()

local pb = class("_PERIOD_CONSUMER_LIB")

-- Period in ms
-- max_buf_size
-- max_batch_size default will be 1024
function pb:initialize(period, max_buf_size, max_batch_size)
	assert(period and max_buf_size)
	self._period = period
	self._max_size = max_buf_size
	self._max_batch_size = max_batch_size or 1024
	self._buf = {}
	self._head = 1	--- 有效数据起始偏移（_buf[self._head..#self._buf]为有效区，drop时仅前进偏移）
	self._cb = nil
end

--- 压缩缓冲区：将有效数据移到数组头部（一次性O(n)，摊销后O(1)/条）
function pb:_compact()
	if self._head > 1 then
		self._buf = table.move(self._buf, self._head, #self._buf, 1, {})
		self._head = 1
	end
end

--- Push one data into buffer
function pb:push(...)
	-- Append to buffer
	self._buf[#self._buf + 1] = {...}
	--print('pb size', self:size())

	--- Check max size
	if not self._max_size then
		return
	end

	--- 超限时丢弃最老数据（head偏移方式，每条O(1)。
	--- 旧的 table.remove(self._buf, 1) 每条要memmove整个数组(10万级约1.6MB)，满载时是消费速率瓶颈）
	local oversize = (#self._buf - self._head + 1) - self._max_size
	while oversize > 0 do
		--- Call data drop callback if has
		local data = self._buf[self._head]
		if self._drop_cb then
			self._drop_cb(table.unpack(data))
		end

		--log.trace("Drop one data")
		self._head = self._head + 1
		oversize = oversize - 1
	end

	--- 已丢弃条目达到阈值时压缩一次，释放其占用的内存
	if self._head >= 512 then
		self:_compact()
	end
end

function pb:_push_front(val_list)
	--- 先压缩使有效数据从下标1开始
	self:_compact()

	--log.trace("_push_front", #self._buf, #val_list)
	-- If there is no new data
	if #self._buf == 0 then
		self._buf = val_list
		self._head = 1
		return
	end

	--- merge data list
	val_list = table.move(self._buf, 1, #self._buf, #val_list + 1, val_list)

	--log.trace("_push_front", #self._buf, #val_list)

	--- Check max size
	if #val_list <= self._max_size then
		self._buf = val_list
		self._head = 1
		return
	end

	--- Drop data
	local drop_size = #val_list - self._max_size
	--log.trace("Drop data count", drop_size)

	--- Update buffer
	self._buf = table.move(val_list, drop_size + 1, #val_list, 1, {})
	self._head = 1

	if not self._drop_cb then
		return
	end

	--- Call data drop callback
	for i = 1, drop_size do
		self._drop_cb(table.unpack(val_list[i]))
	end
end

--- Fire all data
function pb:fire_all(cb)
	local cb = cb or self._cb
	assert(cb)
	--log.trace("Buffer size", #self._buf)

	--- swap buffer in case callback will pause
	self:_compact()
	local buf = self._buf
	self._buf = {}
	self._head = 1

	if #buf <= 0 then
		return true
	end

	local max_batch_size = self._max_batch_size

	--- No more than max batch call once
	if #buf <= max_batch_size then
		--- less than max batch
		if cb(buf) then
			return true
		else
			--- push back to buffer
			self:_push_front(buf)
			return false
		end
	end

	--log.trace("Sperate buffer", #buf)
	--- create sub list and push to callback
	local offset = 1
	while #buf >= offset do
		--- max_batch_size
		local data = table.move(buf, offset, offset + max_batch_size - 1, 1, {})
		assert(#data <= max_batch_size)
		--log.trace("Sperated data", #data)
		if not cb(data) then
			break
		end
		offset = offset + max_batch_size
		skynet.sleep(0) -- Resume other coroutines
	end

	if #buf >= offset then
		if offset ~= 1 then
			buf = table.move(buf, offset, #buf, 1, {})
		end
		---- push back the unfired data
		self:_push_front(buf)
		--log.trace("Now buffer size", #self._buf)
		return false
	end

	return true
end

function pb:reinit(period, size)
	self._period = period or self._period
	self._max_size = size or self._max_size
end

function pb:size()
	return #self._buf - self._head + 1
end

function pb:period()
	return self._period
end

function pb:max_size()
	return self._max_size
end

--
-- callback
-- data drop callback
function pb:start(cb, drop_cb)
	assert(cb)
	self._stop = nil
	self._cb = cb
	self._drop_cb = drop_cb
	skynet.fork(function()
		local begin_fire_all = skynet.now()
		local next_fire_all = begin_fire_all
		while not self._stop do
			--print(self._period // 10, begin_fire_all, next_fire_all, skynet.now())
			next_fire_all = next_fire_all + self._period // 10
			self:fire_all(cb)
			--print(self._period // 10, next_fire_all - skynet.now(), skynet.now())
			skynet.sleep(next_fire_all - skynet.now(), self)
		end
	end)
end

function pb:stop()
	if not self._stop then
		self._stop = true
		skynet.wakeup(self)
	end
end

function pb:__test()
	local o = pb:new(1000, 100, 10)

	local callback_check = 0
	local callback = function(data)
		local cjson = require 'cjson.safe'
		print(cjson.encode(data))
		assert(#data <= 10, 'data size: '..#data)
		assert(callback_check == data[1][1], "callback_check: "..callback_check.." data: "..data[1][1])
		callback_check = callback_check + #data
		--print(data)
		return true
	end

	o:start(callback, function(...) print(...) end)
	local data = 0

	print('work', data)
	while data < 90 do
		o:push(data)
		data = data + 1
	end

	print('enter sleep')
	print(callback_check)
	skynet.sleep(200)
	print('after sleep')
	print(callback_check)

	callback_check = 100

	while data < 200 do
		o:push(data)
		data = data + 1
	end
	print('enter sleep')
	print(callback_check)
	print('after sleep')
	print(callback_check)

	o:stop()

end

return pb
