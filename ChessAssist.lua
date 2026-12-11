-- ChessAssist Final — تحليل وضعيات الشطرنج مع اكتشاف طاولة مرتبط بالمقعد ومحول فيزيائي احتياطي.
-- لا يحرك القطع تلقائياً. يدعم المسح التلقائي بعد تغير الوضعية مع التحقق من قانونية النقلة.
-- موجه لبيئة Roblox/Luau على iPhone/Delta؛ يلزم اختباره داخل التجربة المستهدفة.

local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local UserInputService = game:GetService("UserInputService")
local player = Players.LocalPlayer

local env = (getgenv and getgenv()) or _G
-- إغلاق أي نسخة سابقة كاملة (واجهة + اتصالات + مهام جارية) قبل البدء
if env.__ChessAssistShutdown then
	local okOld, errOld = pcall(env.__ChessAssistShutdown)
	if not okOld then warn("[ChessAssist Final] previous instance shutdown failed: " .. tostring(errOld)) end
	env.__ChessAssistShutdown = nil
end
if env.__ChessAssistConn then
	local okOld, errOld = pcall(function() env.__ChessAssistConn:Disconnect() end)
	if not okOld then warn("[ChessAssist Final] legacy connection cleanup failed: " .. tostring(errOld)) end
	env.__ChessAssistConn = nil
end
if env.__ChessAssistConns then
	for _, c in ipairs(env.__ChessAssistConns) do
		local okOld, errOld = pcall(function() c:Disconnect() end)
		if not okOld then warn("[ChessAssist Final] old connection cleanup failed: " .. tostring(errOld)) end
	end
end

local myConns = {}
env.__ChessAssistConns = myConns
env.__CAOrient = env.__CAOrient or {}
local orientStore = env.__CAOrient
env.__CAHistory = env.__CAHistory or {}
local historyStore = env.__CAHistory
env.__CALocalSearchBusy = env.__CALocalSearchBusy or false

local VERSION_TAG = "ChessAssist Final Piece Recognition v3 (S1-S64 verified square-index calibration)"
local uiBoard = {cacheAt = 0, cache = {}, report = "UI board mode has not scanned yet", arrowGui = nil}
local OPP = {White = "Black", Black = "White"}

-- سجل تشخيصي: يلتقط الأخطاء دون ابتلاعها بصمت ويمنع تكرار رسائل الخطأ المتطابقة
local diagLog = {}
local diagSeen = {}
local function diag(tag, err)
	local entry = tag .. ": " .. tostring(err)
	local now = tick()
	if diagSeen[entry] and now - diagSeen[entry] < 5 then return end
	diagSeen[entry] = now
	diagLog[#diagLog + 1] = entry
	if #diagLog > 40 then table.remove(diagLog, 1) end
	warn("[" .. VERSION_TAG .. "] " .. entry)
end

local function safe(tag, fn, ...)
	local ok, a, b, c = pcall(fn, ...)
	if not ok then diag(tag, a); return false end
	return true, a, b, c
end

local MATE = 90000
local SF_DEPTH = 15       -- الحد الأقصى الآمن لـ stockfish.online (< 16)
local SF_TIMEOUT = 6      -- مهلة الاتصال الافتراضية (ثواني)
local LOCAL_TIME = 7.6    -- بحث متدرج متزامن مع الشبكة؛ الحد الزمني لا يُضاف بعد انتظارها
local LOCAL_FAST_TIME = 4.4
local LOCAL_MAX_DEPTH = 13
local LOCAL_MIN_DEPTH = 4 -- لا نعرض نقلة محلية قبل إكمال هذا العمق
local TT_SIZE = 32768     -- حجم جدول التحويل الواحد (قوة 2)
local MAX_PLY = 64

local PIECE_VALUE = {Pawn = 100, Knight = 320, Bishop = 335, Rook = 500, Queen = 950, King = 20000}
local PIECE_TYPES = {"Knight", "Bishop", "Rook", "Queen", "King", "Pawn"}
local PIECE_CHAR = {Pawn = "P", Knight = "N", Bishop = "B", Rook = "R", Queen = "Q", King = "K"}

local FILES = {"a", "b", "c", "d", "e", "f", "g", "h"}
local FILE_TO_COL = {a = 1, b = 2, c = 3, d = 4, e = 5, f = 6, g = 7, h = 8}

-- كتاب افتتاحيات: احتياطي عند تعذر Stockfish السحابي، ويُعرض مصدره بوضوح
local OPENING_BOOK = {
	["rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w"] = "e2e4",
	["rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b"] = "c7c5",
	["rnbqkbnr/pppppppp/8/8/3P4/8/PPP1PPPP/RNBQKBNR b"] = "g8f6",
	["rnbqkbnr/pppppppp/8/8/2P5/8/PP1PPPPP/RNBQKBNR b"] = "e7e5",
	["rnbqkbnr/pppppppp/8/8/8/5N2/PPPPPPPP/RNBQKB1R b"] = "d7d5",

	["rnbqkbnr/pppp1ppp/8/4p3/4P3/8/PPPP1PPP/RNBQKBNR w"] = "g1f3",
	["rnbqkbnr/pppp1ppp/8/4p3/4P3/5N2/PPPP1PPP/RNBQKB1R b"] = "b8c6",
	["r1bqkbnr/pppp1ppp/2n5/4p3/4P3/5N2/PPPP1PPP/RNBQKB1R w"] = "f1c4",
	["r1bqkbnr/pppp1ppp/2n5/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R b"] = "f8c5",
	["r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w"] = "c2c3",
	["r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/2P2N2/PP1P1PPP/RNBQK2R b"] = "g8f6",
	["r1bqk2r/pppp1ppp/2n2n2/2b1p3/2B1P3/2P2N2/PP1P1PPP/RNBQK2R w"] = "d2d3",
	["r1bqk2r/pppp1ppp/2n2n2/2b1p3/2B1P3/2PP1N2/PP3PPP/RNBQK2R b"] = "d7d6",
	["r1bqk2r/ppp2ppp/2np1n2/2b1p3/2B1P3/2PP1N2/PP3PPP/RNBQK2R w"] = "e1g1",
	["r1bqkbnr/pppp1ppp/2n5/1B2p3/4P3/5N2/PPPP1PPP/RNBQK2R b"] = "a7a6",
	["r1bqkbnr/1ppp1ppp/p1n5/1B2p3/4P3/5N2/PPPP1PPP/RNBQK2R w"] = "b5a4",
	["r1bqkbnr/1ppp1ppp/p1n5/4p3/B3P3/5N2/PPPP1PPP/RNBQK2R b"] = "g8f6",
	["r1bqkb1r/1ppp1ppp/p1n2n2/4p3/B3P3/5N2/PPPP1PPP/RNBQK2R w"] = "e1g1",

	["rnbqkbnr/pp1ppppp/8/2p5/4P3/8/PPPP1PPP/RNBQKBNR w"] = "g1f3",
	["rnbqkbnr/pp1ppppp/8/2p5/4P3/5N2/PPPP1PPP/RNBQKB1R b"] = "d7d6",
	["rnbqkbnr/pp2pppp/3p4/2p5/4P3/5N2/PPPP1PPP/RNBQKB1R w"] = "d2d4",
	["rnbqkbnr/pp2pppp/3p4/2p5/3PP3/5N2/PPP2PPP/RNBQKB1R b"] = "c5d4",
	["rnbqkbnr/pp2pppp/3p4/8/3NP3/8/PPP2PPP/RNBQKB1R b"] = "g8f6",
	["rnbqkb1r/pp2pppp/3p1n2/8/3NP3/8/PPP2PPP/RNBQKB1R w"] = "b1c3",
	["rnbqkb1r/pp2pppp/3p1n2/8/3NP3/2N5/PPP2PPP/R1BQKB1R b"] = "a7a6",

	["rnbqkbnr/pppp1ppp/4p3/8/4P3/8/PPPP1PPP/RNBQKBNR w"] = "d2d4",
	["rnbqkbnr/pppp1ppp/4p3/8/3PP3/8/PPP2PPP/RNBQKBNR b"] = "d7d5",
	["rnbqkbnr/pp1ppppp/2p5/8/4P3/8/PPPP1PPP/RNBQKBNR w"] = "d2d4",
	["rnbqkbnr/pp1ppppp/2p5/8/3PP3/8/PPP2PPP/RNBQKBNR b"] = "d7d5",

	["rnbqkbnr/ppp1pppp/8/3p4/3P4/8/PPP1PPPP/RNBQKBNR w"] = "c2c4",
	["rnbqkbnr/ppp1pppp/8/3p4/2PP4/8/PP2PPPP/RNBQKBNR b"] = "e7e6",
	["rnbqkbnr/ppp2ppp/4p3/3p4/2PP4/8/PP2PPPP/RNBQKBNR w"] = "b1c3",
	["rnbqkbnr/ppp2ppp/4p3/3p4/2PP4/2N5/PP2PPPP/R1BQKBNR b"] = "g8f6",
	["rnbqkb1r/ppp2ppp/4pn2/3p4/2PP4/2N5/PP2PPPP/R1BQKBNR w"] = "g1f3",
	["rnbqkb1r/ppp2ppp/4pn2/3p4/2PP4/2N2N2/PP2PPPP/R1BQKB1R b"] = "f8e7",
	["rnbqk2r/ppp1bppp/4pn2/3p4/2PP4/2N2N2/PP2PPPP/R1BQKB1R w"] = "c1f4",
	["rnbqkb1r/pppppppp/5n2/8/3P4/8/PPP1PPPP/RNBQKBNR w"] = "c2c4",
	["rnbqkb1r/pppppppp/5n2/8/2PP4/8/PP2PPPP/RNBQKBNR b"] = "g7g6",
	["rnbqkb1r/pppppp1p/5np1/8/2PP4/8/PP2PPPP/RNBQKBNR w"] = "b1c3",
	["rnbqkb1r/pppppp1p/5np1/8/2PP4/2N5/PP2PPPP/R1BQKBNR b"] = "f8g7",
	["rnbqk2r/ppppppbp/5np1/8/2PP4/2N5/PP2PPPP/R1BQKBNR w"] = "e2e4",
}

----------------------------------------------------------------------
-- أدوات Roblox
----------------------------------------------------------------------
local function getPieceType(name)
	local lower = string.lower(tostring(name or ""))
	local code = lower:match("^([wb])([pnbrqk])$")
	if code then
		local byLetter = {p = "Pawn", n = "Knight", b = "Bishop", r = "Rook", q = "Queen", k = "King"}
		return byLetter[lower:sub(2, 2)]
	end
	local prefixed = lower:match("^[wb](%a+)$")
	local searchName = prefixed or lower
	for _, k in ipairs(PIECE_TYPES) do
		if string.find(searchName, string.lower(k), 1, true) then return k end
	end
	return nil
end

local function getPartPos(obj)
	if not obj then return nil end
	if obj:IsA("BasePart") then return obj.Position end
	if obj:IsA("Model") then
		local ok, pos = pcall(function()
			return obj.PrimaryPart and obj.PrimaryPart.Position or obj:GetPivot().Position
		end)
		if ok then return pos end
	elseif obj:IsA("Folder") then
		for _, child in ipairs(obj:GetChildren()) do
			local pos = getPartPos(child)
			if pos then return pos end
		end
	end
	return nil
end

local function isPieceDead(obj)
	if not obj or not obj.Parent then return true end
	if obj:GetAttribute("Dead") == true or obj:GetAttribute("Captured") == true or obj:GetAttribute("Eliminated") == true then
		return true
	end
	local lower = string.lower(obj.Name)
	if string.find(lower, "dead", 1, true) or string.find(lower, "captured", 1, true) then return true end
	if obj:IsA("BasePart") then
		return obj.Transparency >= 0.95
	elseif obj:IsA("Model") then
		for _, d in ipairs(obj:GetDescendants()) do
			if d:IsA("BasePart") and d.Transparency < 0.95 then return false end
		end
		return true
	end
	return false
end

-- اكتشاف متعدد للهياكل: لا نفترض وجود Workspace.ChessSystem حصراً.
-- ندعم الجذر القديم، وأسماء شائعة أخرى، والطاولات المعلّمة Tags.
local function normInstanceName(value)
	return string.lower(tostring(value or "")):gsub("[^%w]", "")
end

local WHITE_FOLDER_NAMES = {
	white = true, whitepieces = true, whitepiece = true, whiteside = true,
	whiteteam = true, light = true, lightpieces = true, playerwhite = true,
	whiteplayer = true, pieceswhite = true, whitechesspieces = true,
}
local BLACK_FOLDER_NAMES = {
	black = true, blackpieces = true, blackpiece = true, blackside = true,
	blackteam = true, dark = true, darkpieces = true, playerblack = true,
	blackplayer = true, piecesblack = true, blackchesspieces = true,
}
local BOARD_FOLDER_NAMES = {
	board = true, chessboard = true, boardtiles = true, tiles = true,
	squares = true, cells = true, spaces = true, grid = true, gridtiles = true,
	playingboard = true, gameboard = true,
}

local function isContainer(inst)
	return inst and (inst:IsA("Model") or inst:IsA("Folder"))
end

local function findDirectAlias(root, aliases)
	if not root then return nil end
	for _, child in ipairs(root:GetChildren()) do
		if aliases[normInstanceName(child.Name)] then return child end
	end
	return nil
end

-- يختار أقرب جذر مُسمّى للشطرنج يحتوي مقعد اللاعب. لا يعتبر المقعد نفسه رقعة.
local function findSeatChessRoot(seat)
	if not seat then return nil end
	local cur = seat.Parent
	local fallbackRoot = nil
	for depth = 1, 10 do
		if not cur or cur == workspace then break end
		if isContainer(cur) then
			local n = normInstanceName(cur.Name)
			local explicit = string.find(n, "chess", 1, true)
				or string.find(n, "tableset", 1, true)
				or string.find(n, "chessset", 1, true)
			local attr = false
			pcall(function()
				attr = cur:GetAttribute("IsChessTable") == true
					or cur:GetAttribute("ChessTable") == true
			end)
			if explicit or attr then return cur end
			-- للأنظمة التي تسمي الطاولة اسماً عاماً: احتفظ بأقرب حاوية ليست مجرد موديل كرسي.
			local isSeatContainer = string.find(n, "chair", 1, true) or string.find(n, "seat", 1, true)
			if not isSeatContainer and not fallbackRoot then fallbackRoot = cur end
		end
		cur = cur.Parent
	end
	return fallbackRoot
end

local function resolveTableAdapter(searchRoot)
	if not isContainer(searchRoot) then return nil end
	local nodes = {searchRoot}
	local depths = {[searchRoot] = 0}
	local head = 1
	while head <= #nodes do
		local node = nodes[head]
		head += 1
		local depth = depths[node] or 0
		local whiteFolder = findDirectAlias(node, WHITE_FOLDER_NAMES)
		local blackFolder = findDirectAlias(node, BLACK_FOLDER_NAMES)
		local boardFolder = findDirectAlias(node, BOARD_FOLDER_NAMES)
		if whiteFolder and blackFolder and boardFolder then
			return {
				searchRoot = searchRoot,
				chessFolder = node,
				boardFolder = boardFolder,
				whiteFolder = whiteFolder,
				blackFolder = blackFolder,
			}
		end
		if depth < 6 then
			for _, child in ipairs(node:GetChildren()) do
				if isContainer(child) then
					depths[child] = depth + 1
					nodes[#nodes + 1] = child
				end
			end
		end
	end
	return nil
end

local function tableStableKey(tbl)
	if not tbl then return "unknown-table" end
	local ok, full = pcall(function() return tbl:GetFullName() end)
	if ok and type(full) == "string" then return full end
	return tostring(tbl.Name)
end

local discoveryCache = {at = 0, list = {}}
local tableAdapterCache = setmetatable({}, {__mode = "k"})
local lastDiscoveryReport = "لم يبدأ اكتشاف الطاولات بعد."
local lastPhysicalDiscoveryReport = "لم يبدأ فحص الطاولة ثلاثية الأبعاد بعد."
local lastTableScanReason = ""
local DISCOVERY_CACHE_SECONDS = 5.0
local MAX_TABLE_DISTANCE = 180

local function buildChessTableList()
	local char = player.Character
	local rootPart = char and char:FindFirstChild("HumanoidRootPart")
	local hum = char and char:FindFirstChildWhichIsA("Humanoid")
	local seat = hum and hum.SeatPart
	local seatSource = seat and "Humanoid.SeatPart" or "SeatPart=nil"
	-- دعم أنظمة الجلوس المخصصة التي لا تضبط Humanoid.SeatPart:
	-- لا نستخدم مقعداً قريباً إلا إذا كانت Humanoid.Sit=true وكان المقعد داخل جذر شطرنج معروف.
	if not seat and hum and hum.Sit == true and rootPart then
		local okNearby, nearbyParts = pcall(function()
			local params = OverlapParams.new()
			params.FilterType = Enum.RaycastFilterType.Exclude
			params.FilterDescendantsInstances = {char}
			params.MaxParts = 80
			return workspace:GetPartBoundsInRadius(rootPart.Position, 10, params)
		end)
		if okNearby and type(nearbyParts) == "table" then
			local bestSeat, bestDistance = nil, math.huge
			for _, part in ipairs(nearbyParts) do
				if part:IsA("BasePart") then
					local n = normInstanceName(part.Name)
					if string.find(n, "seat", 1, true) or string.find(n, "chair", 1, true) then
						if findSeatChessRoot(part) then
							local d = (part.Position - rootPart.Position).Magnitude
							if d < bestDistance then bestSeat, bestDistance = part, d end
						end
					end
				end
			end
			if bestSeat then seat, seatSource = bestSeat, "nearby custom seat (Humanoid.Sit)" end
		end
	end
	local seatChessRoot = findSeatChessRoot(seat)
	local cam = workspace.CurrentCamera
	local refPos = (seat and seat.Position) or (rootPart and rootPart.Position) or (cam and cam.CFrame.Position) or Vector3.zero
	local roots, seenRoots = {}, {}
	local function isOwnVisual(inst)
		local cur = inst
		while cur and cur ~= workspace do
			local name = tostring(cur.Name or "")
			if name == "ChessHintVisuals" or name == "ChessAssistArrowGui" or name == "ChessBestMoveGui" then return true end
			cur = cur.Parent
		end
		return false
	end
	local function addRoot(inst)
		if isContainer(inst) and inst ~= workspace and not isOwnVisual(inst) and not seenRoots[inst] then
			seenRoots[inst] = true
			roots[#roots + 1] = inst
		end
	end
	local function addAncestors(inst, count)
		local cur = inst
		for _ = 1, count do
			if not cur or cur == workspace then break end
			addRoot(cur)
			cur = cur.Parent
		end
	end

	-- المسار القديم يبقى مدعوماً، لكن ليس شرطاً.
	local legacy = workspace:FindFirstChild("ChessSystem")
	if legacy then
		addRoot(legacy)
		for _, child in ipairs(legacy:GetChildren()) do addRoot(child) end
	end

	-- إذا كان اللاعب جالساً، افحص جذر ChessTableset المرتبط بالمقعد قبل المسح العام.
	if seat then
		addAncestors(seat, 7)
		if seatChessRoot then addRoot(seatChessRoot) end
	end

	-- Tags اختيارية ومفيدة في الألعاب التي تضع وسوماً للطاولة/اللوحة.
	local tagNames = {"ChessTable", "ChessBoard", "Chess"}
	local okCollection, collection = pcall(function() return game:GetService("CollectionService") end)
	if okCollection and collection then
		for _, tag in ipairs(tagNames) do
			local okTagged, tagged = pcall(function() return collection:GetTagged(tag) end)
			if okTagged and type(tagged) == "table" then
				for _, inst in ipairs(tagged) do addAncestors(inst, 3) end
			end
		end
	end

	-- فحص أسماء/خصائص مرشّحة فقط. لا نحلّل كل Model عشوائياً ولا نفترض اسم جذر ثابت.
	local okDesc, descendants = false, nil
	-- عند وجود ChessTableset مرتبط بالمقعد، لا داعي لمسح كل Workspace بحثاً عن أسماء عشوائية.
	if not seatChessRoot then okDesc, descendants = pcall(function() return workspace:GetDescendants() end) end
	if okDesc and type(descendants) == "table" then
		for _, inst in ipairs(descendants) do
			if isContainer(inst) and not isOwnVisual(inst) then
				local n = normInstanceName(inst.Name)
				local hasTagAttr = false
				pcall(function()
					hasTagAttr = inst:GetAttribute("IsChessTable") == true
						or inst:GetAttribute("ChessTable") == true
						or inst:GetAttribute("IsChessBoard") == true
				end)
				local likelyName = string.find(n, "chess", 1, true) or string.find(n, "board", 1, true)
					or string.find(n, "table", 1, true) or string.find(n, "tile", 1, true)
				if hasTagAttr or likelyName then addAncestors(inst, 3) end
				-- يلتقط البنى ذات الأسماء العامة مثل TableA/Board01 إذا كانت المجلدات قياسية.
				if findDirectAlias(inst, WHITE_FOLDER_NAMES) and findDirectAlias(inst, BLACK_FOLDER_NAMES)
					and findDirectAlias(inst, BOARD_FOLDER_NAMES) then
					addRoot(inst)
				end
			end
		end
	end

	local byChessFolder = {}
	local list, scanned, rejected, unmatched = {}, 0, 0, 0
	local rejectionSamples, unmatchedSamples = {}, {}
	for _, candidateRoot in ipairs(roots) do
		scanned += 1
		local adapter = resolveTableAdapter(candidateRoot)
		-- بعض التجارب (ومنها البنية الظاهرة في تقرير المستخدم) تضع الكراسي واللوحة
		-- والقطع في Models مختلفة، لا في White/Black/Board folders متجاورة.
		-- نسمح بمسار فيزيائي مرشح فقط لجذر ChessTableset الذي يحتوي مقعد اللاعب.
		if not adapter and seatChessRoot and candidateRoot == seatChessRoot then
			adapter = {mode = "physical", searchRoot = candidateRoot, chessFolder = candidateRoot,
				tableRoot = candidateRoot, boardFolder = nil, whiteFolder = nil, blackFolder = nil}
		end
		if adapter then
			local chessFolder = adapter.chessFolder
			if not byChessFolder[chessFolder] then
				byChessFolder[chessFolder] = true
				local tableRoot = chessFolder
				if normInstanceName(chessFolder.Name) == "chess" and isContainer(chessFolder.Parent) then
					tableRoot = chessFolder.Parent
				end
				adapter.tableRoot = tableRoot
				tableAdapterCache[tableRoot] = adapter
				local boardPos = getPartPos(adapter.boardFolder) or getPartPos(tableRoot)
				local dist = boardPos and (boardPos - refPos).Magnitude or math.huge
				local seated = false
				if seat then
					local okSeat, value = pcall(function() return seat:IsDescendantOf(tableRoot) end)
					seated = okSeat and value == true
				end
				if dist <= MAX_TABLE_DISTANCE or seated then
					local id = tableStableKey(tableRoot)
					list[#list + 1] = {
						tbl = tableRoot, name = tableRoot.Name, id = id, dist = dist,
						seated = seated, adapter = adapter,
					}
				else
					rejected += 1
					if #rejectionSamples < 3 then rejectionSamples[#rejectionSamples + 1] = tableRoot.Name .. " (بعيد " .. string.format("%.0f", dist) .. " studs)" end
				end
			end
		else
			unmatched += 1
			if #unmatchedSamples < 3 then unmatchedSamples[#unmatchedSamples + 1] = candidateRoot.Name end
		end
	end

	table.sort(list, function(a, b)
		if a.seated ~= b.seated then return a.seated end
		return a.dist < b.dist
	end)
	local seatText = seat and ("Seat=" .. seat:GetFullName() .. " [" .. seatSource .. "]") or "SeatPart=nil (لا يوجد مقعد قياسي أو مقعد مخصص موثوق قرب اللاعب)"
	local rejectsText = (#rejectionSamples > 0) and table.concat(rejectionSamples, " | ") or "none"
	local unmatchedText = (#unmatchedSamples > 0) and table.concat(unmatchedSamples, ",") or "none"
	local seatTreeText = "seatRoot=nil"
	if seatChessRoot then
		local childNames = {}
		for _, ch in ipairs(seatChessRoot:GetChildren()) do
			if #childNames >= 12 then break end
			childNames[#childNames + 1] = ch.Name .. "[" .. ch.ClassName .. "]"
		end
		seatTreeText = "seatRoot=" .. seatChessRoot:GetFullName() .. " children=" .. table.concat(childNames, ",")
	end
	lastDiscoveryReport = string.format(
		"Discovery: %d candidate roots checked; %d candidate adapters; %d unmatched roots; %d out-of-range; %s; %s; unmatched=%s; far=%s",
		scanned, #list, unmatched, rejected, seatText, seatTreeText, unmatchedText, rejectsText
	)
	lastPhysicalDiscoveryReport = lastDiscoveryReport
	return list
end

local function listChessTables(forceRefresh)
	if forceRefresh or tick() - discoveryCache.at >= DISCOVERY_CACHE_SECONDS then
		discoveryCache.list = buildChessTableList()
		discoveryCache.at = tick()
	end
	local list = {}
	local char = player.Character
	local rootPart = char and char:FindFirstChild("HumanoidRootPart")
	local hum = char and char:FindFirstChildWhichIsA("Humanoid")
	local seat = hum and hum.SeatPart
	local cam = workspace.CurrentCamera
	local refPos = (seat and seat.Position) or (rootPart and rootPart.Position) or (cam and cam.CFrame.Position) or Vector3.zero
	for _, entry in ipairs(discoveryCache.list) do
		if entry.tbl and entry.tbl.Parent then
			local copy = table.clone(entry)
			local okSeat, value = false, false
			if seat then okSeat, value = pcall(function() return seat:IsDescendantOf(entry.tbl) end) end
			copy.seated = okSeat and value == true
			local boardPos = (entry.adapter and getPartPos(entry.adapter.boardFolder)) or getPartPos(entry.tbl)
			copy.dist = boardPos and (boardPos - refPos).Magnitude or math.huge
			if copy.dist <= MAX_TABLE_DISTANCE or copy.seated then list[#list + 1] = copy end
		end
	end
	table.sort(list, function(a, b)
		if a.seated ~= b.seated then return a.seated end
		return a.dist < b.dist
	end)
	return list
end

-- Screen-UI board adapter: separate from the existing physical-table adapter.
-- Supports regular 8x8 GuiObject grids and named Board/Squares layers across ScreenGuis; unknown piece identities are never guessed.
function uiBoard.isGuiVisible(obj, screen)
	if not obj or not obj:IsA("GuiObject") then return false end
	local ok, visible = pcall(function()
		if not screen.Enabled then return false end
		if obj.AbsoluteSize.X < 1 or obj.AbsoluteSize.Y < 1 then return false end
		local cur = obj
		while cur and cur ~= screen do
			if cur:IsA("GuiObject") and not cur.Visible then return false end
			cur = cur.Parent
		end
		return cur == screen
	end)
	return ok and visible == true
end

function uiBoard.getScreenGui(obj)
	local cur = obj
	while cur do
		if cur:IsA("ScreenGui") then return cur end
		cur = cur.Parent
	end
	return nil
end

-- Some experiences split one visual board across multiple ScreenGuis.
-- Validate visibility against the object's own ScreenGui instead of forcing every
-- board layer and piece sprite to belong to one ScreenGui hierarchy.
function uiBoard.isGuiVisibleAny(obj)
	if not obj or not obj:IsA("GuiObject") then return false end
	local ok, visible = pcall(function()
		if obj.AbsoluteSize.X < 1 or obj.AbsoluteSize.Y < 1 then return false end
		local cur = obj
		while cur do
			if cur:IsA("GuiObject") and not cur.Visible then return false end
			if cur:IsA("ScreenGui") then return cur.Enabled == true end
			cur = cur.Parent
		end
		return false
	end)
	return ok and visible == true
end

function uiBoard.isVisibleForWrapper(obj, wrapper)
	if wrapper and wrapper.screenGuis then return uiBoard.isGuiVisibleAny(obj) end
	return wrapper and uiBoard.isGuiVisible(obj, wrapper.screenGui) or false
end

function uiBoard.collectScreenObjects(screens)
	local all, seen = {}, {}
	for _, screen in ipairs(screens or {}) do
		local ok, descendants = pcall(function() return screen:GetDescendants() end)
		if ok and type(descendants) == "table" and #descendants <= 12000 then
			for _, obj in ipairs(descendants) do
				if not seen[obj] then
					seen[obj] = true
					all[#all + 1] = obj
				end
			end
		end
	end
	return all
end

function uiBoard.isTileCandidate(obj, screen)
	if not uiBoard.isGuiVisible(obj, screen) then return false end
	local class = obj.ClassName
	if class ~= "Frame" and class ~= "ImageLabel" and class ~= "ImageButton" and class ~= "TextButton" then return false end
	local ok, good = pcall(function()
		local size = obj.AbsoluteSize
		if size.X < 14 or size.Y < 14 then return false end
		local cam = workspace.CurrentCamera
		local viewport = cam and cam.ViewportSize or Vector2.new(4096, 4096)
		if size.X > viewport.X * 0.48 or size.Y > viewport.Y * 0.48 then return false end
		local ratio = size.X / math.max(1, size.Y)
		if ratio < 0.82 or ratio > 1.22 then return false end
		if obj:IsA("ImageLabel") or obj:IsA("ImageButton") then
			return obj.Image ~= "" or obj.BackgroundTransparency < 0.95
		end
		return obj.BackgroundTransparency < 0.98 or string.find(string.lower(obj.Name), "tile", 1, true)
			or string.find(string.lower(obj.Name), "square", 1, true)
	end)
	return ok and good == true
end

function uiBoard.cluster(values, tolerance)
	table.sort(values)
	local out = {}
	for _, value in ipairs(values) do
		local last = out[#out]
		if not last or math.abs(value - last.center) > tolerance then
			out[#out + 1] = {center = value, sum = value, count = 1}
		else
			last.sum += value
			last.count += 1
			last.center = last.sum / last.count
		end
	end
	return out
end

function uiBoard.colorOf(obj)
	local ok, c = pcall(function()
		if obj.BackgroundTransparency < 0.75 then return obj.BackgroundColor3 end
		return nil
	end)
	return ok and c or nil
end

function uiBoard.colorDiff(a, b)
	if not a or not b then return 0 end
	return math.abs(a.R - b.R) + math.abs(a.G - b.G) + math.abs(a.B - b.B)
end

function uiBoard.evaluateGrid(screen, group)
	if #group < 56 then return nil end
	local xs, ys = {}, {}
	for _, rec in ipairs(group) do
		xs[#xs + 1] = rec.x
		ys[#ys + 1] = rec.y
	end
	local tolX = math.max(3, group[1].w * 0.22)
	local tolY = math.max(3, group[1].h * 0.22)
	local xc = uiBoard.cluster(xs, tolX)
	local yc = uiBoard.cluster(ys, tolY)
	if #xc < 8 or #yc < 8 then return nil end
	local cellMap = {}
	for yi = 1, #yc do cellMap[yi] = {} end
	for _, rec in ipairs(group) do
		local xi, yi, xd, yd = nil, nil, math.huge, math.huge
		for i, cl in ipairs(xc) do local d = math.abs(rec.x - cl.center); if d < xd then xi, xd = i, d end end
		for i, cl in ipairs(yc) do local d = math.abs(rec.y - cl.center); if d < yd then yi, yd = i, d end end
		if xi and yi and xd <= tolX and yd <= tolY then
			local old = cellMap[yi][xi]
			if not old or (rec.w * rec.h) > (old.w * old.h) then cellMap[yi][xi] = rec end
		end
	end
	local best = nil
	for xStart = 1, #xc - 7 do
		for yStart = 1, #yc - 7 do
			local cells, found = {}, 0
			for r = 1, 8 do
				cells[r] = {}
				for c = 1, 8 do
					local rec = cellMap[yStart + r - 1] and cellMap[yStart + r - 1][xStart + c - 1]
					cells[r][c] = rec
					if rec then found += 1 end
				end
			end
			if found >= 56 then
				local dx, dy = {}, {}
				for i = 1, 7 do
					dx[i] = xc[xStart + i].center - xc[xStart + i - 1].center
					dy[i] = yc[yStart + i].center - yc[yStart + i - 1].center
				end
				table.sort(dx); table.sort(dy)
				local mx, my = dx[4], dy[4]
				local regular = mx > 4 and my > 4
				for i = 1, 7 do
					if math.abs(dx[i] - mx) > mx * 0.24 or math.abs(dy[i] - my) > my * 0.24 then regular = false end
				end
				local ratio = mx / math.max(1, my)
				if regular and ratio >= 0.78 and ratio <= 1.28 then
					local alternating, edgeCount = 0, 0
					for r = 1, 8 do
						for c = 1, 8 do
							local a = cells[r][c] and cells[r][c].color
							if a then
								if c < 8 then
									local b = cells[r][c + 1] and cells[r][c + 1].color
									if b then edgeCount += 1; if uiBoard.colorDiff(a, b) > 0.18 then alternating += 1 end end
								end
								if r < 8 then
									local b = cells[r + 1][c] and cells[r + 1][c].color
									if b then edgeCount += 1; if uiBoard.colorDiff(a, b) > 0.18 then alternating += 1 end end
								end
							end
						end
					end
					local checker = edgeCount > 0 and (alternating / edgeCount) or 0
					if found >= 60 or checker >= 0.56 then
						local score = found * 10 + checker * 90 + math.min(20, #group * 0.02)
						if not best or score > best.score then
							best = {cells = cells, score = score, found = found, checker = checker,
								left = xc[xStart].center - group[1].w / 2,
							top = yc[yStart].center - group[1].h / 2,
								cellW = mx, cellH = my, screen = screen}
						end
					end
				end
			end
		end
	end
	return best
end

function uiBoard.readText(obj)
	local ok, value = pcall(function()
		if obj:IsA("TextLabel") or obj:IsA("TextButton") or obj:IsA("TextBox") then return obj.Text end
		return nil
	end)
	return ok and type(value) == "string" and value or nil
end

function uiBoard.attr(obj, names)
	for _, name in ipairs(names) do
		local ok, value = pcall(function() return obj:GetAttribute(name) end)
		if ok and value ~= nil then return tostring(value) end
	end
	return nil
end

function uiBoard.normalizeSide(value)
	local v = string.lower(tostring(value or ""))
	if v == "white" or v == "w" or v == "light" or v == "ivory" then return "White" end
	if v == "black" or v == "b" or v == "dark" then return "Black" end
	return nil
end

function uiBoard.pathInfo(obj, stopRoot)
	local flags, names = {}, {}
	local cur = obj
	for depth = 1, 18 do
		if not cur then break end
		local rawName = tostring(cur.Name or "")
		local low = normInstanceName(rawName)
		flags[low] = true
		names[#names + 1] = rawName
		if cur == stopRoot then break end
		cur = cur.Parent
	end
	local excludedNames = {
		background = true, bgstyle = true, floater = true, coords = true, coordinates = true,
		highlights = true, hints = true, tutorialstars = true, variant = true,
	}
	local excluded = false
	for name in pairs(excludedNames) do
		if flags[name] then excluded = true; break end
	end
	if flags["file1"] or flags["file2"] or flags["file3"] or flags["file4"] or flags["file5"]
		or flags["file6"] or flags["file7"] or flags["file8"]
		or flags["rank1"] or flags["rank2"] or flags["rank3"] or flags["rank4"]
		or flags["rank5"] or flags["rank6"] or flags["rank7"] or flags["rank8"] then excluded = true end
	local inPieces = flags.pieces or flags.chesspieces or flags.piececontainer or flags.chesspiececontainer
		or flags.pieceslayer or flags.piecelayer or flags.piecevisuals or flags.chessmen or flags.gamepieces
	return flags, table.concat(names, " "), inPieces == true, excluded, flags.shades == true
end

function uiBoard.isDescendantOf(obj, root)
	local cur = obj
	while cur do
		if cur == root then return true end
		cur = cur.Parent
	end
	return false
end

function uiBoard.imageData(obj)
	local data = {asset = nil, assetId = nil, tint = nil, brightness = nil,
		offX = 0, offY = 0, rectW = 0, rectH = 0, transparency = 0, zIndex = 0}
	local ok = pcall(function()
		if obj:IsA("ImageLabel") or obj:IsA("ImageButton") then
			data.asset = obj.Image
			data.tint = obj.ImageColor3
			data.transparency = obj.ImageTransparency
			data.zIndex = obj.ZIndex
			local off, size = obj.ImageRectOffset, obj.ImageRectSize
			data.offX, data.offY = math.floor(off.X + 0.5), math.floor(off.Y + 0.5)
			data.rectW, data.rectH = math.floor(size.X + 0.5), math.floor(size.Y + 0.5)
			if data.tint then
				data.brightness = 0.2126 * data.tint.R + 0.7152 * data.tint.G + 0.0722 * data.tint.B
			end
		end
	end)
	if not ok then return data end
	if type(data.asset) == "string" and data.asset ~= "" then
		data.assetId = string.match(data.asset, "%d+") or data.asset
	end
	local tint = data.tint
	local tr, tg, tb = 20, 20, 20
	if tint then
		tr = math.floor(math.clamp(tint.R, 0, 1) * 20 + 0.5)
		tg = math.floor(math.clamp(tint.G, 0, 1) * 20 + 0.5)
		tb = math.floor(math.clamp(tint.B, 0, 1) * 20 + 0.5)
	end
	if data.assetId then
		data.baseKey = tostring(data.assetId) .. "|" .. data.offX .. "," .. data.offY .. "," .. data.rectW .. "," .. data.rectH
		data.fullKey = data.baseKey .. "|t=" .. tr .. "," .. tg .. "," .. tb
	end
	return data
end

function uiBoard.pieceInfo(obj, screen, assetMap, tintSide, inPieces)
	local flags, joined = uiBoard.pathInfo(obj, screen)
	local text = uiBoard.readText(obj) or ""
	local pType = getPieceType(joined)
	local side = nil
	local typeAttrs = {"PieceType", "ChessPieceType", "Type", "Kind", "ChessType"}
	local sideAttrs = {"PieceColor", "Side", "Team", "ChessSide", "OwnerSide", "PlayerColor", "ColorSide"}
	local cur = obj
	for depth = 1, 12 do
		if not cur then break end
		local aType = uiBoard.attr(cur, typeAttrs)
		local aSide = uiBoard.attr(cur, sideAttrs)
		if aType then pType = getPieceType(aType) or pType end
		if not side and aSide then side = uiBoard.normalizeSide(aSide) end
		cur = cur.Parent
	end
	if not side then
		for name in pairs(flags) do
			if string.find(name, "white", 1, true) or string.find(name, "light", 1, true) or name == "ivory" then side = "White"; break end
			if string.find(name, "black", 1, true) or string.find(name, "dark", 1, true) then side = "Black"; break end
		end
	end
	local glyphs = {
		["♔"] = {"King", "White"}, ["♕"] = {"Queen", "White"}, ["♖"] = {"Rook", "White"},
		["♗"] = {"Bishop", "White"}, ["♘"] = {"Knight", "White"}, ["♙"] = {"Pawn", "White"},
		["♚"] = {"King", "Black"}, ["♛"] = {"Queen", "Black"}, ["♜"] = {"Rook", "Black"},
		["♝"] = {"Bishop", "Black"}, ["♞"] = {"Knight", "Black"}, ["♟"] = {"Pawn", "Black"},
	}
	for glyph, pair in pairs(glyphs) do
		if string.find(text, glyph, 1, true) then pType, side = pair[1], pair[2]; break end
	end
	-- Single-letter algebraic labels such as File2='b' are coordinates, not pieces.
	-- Accept a one-letter piece code only inside the dedicated Pieces layer.
	if not pType and inPieces and #text == 1 then
		local letter = string.lower(text)
		local map = {p = "Pawn", n = "Knight", b = "Bishop", r = "Rook", q = "Queen", k = "King"}
		pType = map[letter]
	end
	local data = uiBoard.imageData(obj)
	local asset = data.asset
	if asset and asset ~= "" then
		local function applyMapEntry(entry)
			if type(entry) == "string" then
				pType = getPieceType(entry) or pType
				local low = string.lower(entry)
				if not side and string.find(low, "white", 1, true) then side = "White"
				elseif not side and string.find(low, "black", 1, true) then side = "Black" end
			elseif type(entry) == "table" then
				pType = getPieceType(entry.type or entry.PieceType or entry.piece) or pType
				side = uiBoard.normalizeSide(entry.color or entry.side or entry.PieceColor) or side
			end
		end
		local manualEntry = assetMap[data.fullKey] or assetMap[data.baseKey] or assetMap[asset] or assetMap[data.assetId]
		local autoMap = env.__CAUIPieceMapAuto
		local autoEntry = type(autoMap) == "table" and (autoMap[data.fullKey] or autoMap[data.baseKey] or autoMap[asset] or autoMap[data.assetId]) or nil
		applyMapEntry(autoEntry)
		applyMapEntry(manualEntry) -- explicit user mapping always wins
	end
	side = side or tintSide
	return pType, side, asset, joined, text, data
end

function uiBoard.describePieceVisual(obj, wrapper)
	local data = uiBoard.imageData(obj)
	local p, z = obj.AbsolutePosition, obj.AbsoluteSize
	local cx, cy = p.X + z.X / 2, p.Y + z.Y / 2
	local col = (cx - wrapper.left) / math.max(1, wrapper.cellW)
	local row = (cy - wrapper.top) / math.max(1, wrapper.cellH)
	local _, path, inPieces, excluded, inShades = uiBoard.pathInfo(obj, wrapper.geometryContainer)
	return tostring(obj.Name) .. "|class=" .. obj.ClassName .. "|asset=" .. tostring(data.asset or "none")
		.. "|rect=" .. data.offX .. "," .. data.offY .. "," .. data.rectW .. "," .. data.rectH
		.. "|tint=" .. (data.tint and string.format("%.2f,%.2f,%.2f", data.tint.R, data.tint.G, data.tint.B) or "none")
		.. "|alpha=" .. string.format("%.2f", data.transparency or 0)
		.. "|z=" .. tostring(data.zIndex) .. "|cell=" .. string.format("%.2f,%.2f", col, row)
		.. "|pieces=" .. tostring(inPieces) .. "|shade=" .. tostring(inShades)
		.. "|excluded=" .. tostring(excluded) .. "|path=" .. string.sub(path, 1, 120)
end

function uiBoard.screenCandidates(force)
	if not force and tick() - uiBoard.cacheAt < 1.0 then return uiBoard.cache end
	local playerGui = player:FindFirstChildOfClass("PlayerGui") or player:FindFirstChild("PlayerGui")
	if not playerGui then
		uiBoard.cache, uiBoard.report, uiBoard.cacheAt = {}, "PlayerGui not available", tick()
		return uiBoard.cache
	end
	local screens = {}
	for _, inst in ipairs(playerGui:GetDescendants()) do
		if inst:IsA("ScreenGui") and inst.Name ~= "ChessBestMoveGui" and inst.Name ~= "ChessAssistArrowGui" then
			local ok, enabled = pcall(function() return inst.Enabled end)
			if ok and enabled then screens[#screens + 1] = inst end
		end
	end
	local found, screenStats = {}, {}
	for _, screen in ipairs(screens) do
		local screenFoundStart = #found
		local okDesc, descendants = pcall(function() return screen:GetDescendants() end)
		if okDesc and type(descendants) == "table" and #descendants <= 5000 then
			local candidates = {}
			local classCounts, viewportSamples = {}, {}
			for _, obj in ipairs(descendants) do
				classCounts[obj.ClassName] = (classCounts[obj.ClassName] or 0) + 1
				if obj:IsA("ViewportFrame") and #viewportSamples < 5 then
					local nested, parts, models, worldModels = {}, 0, 0, 0
					local okNested, nestedResult = pcall(function() return obj:GetDescendants() end)
					if okNested then nested = nestedResult end
					for _, child in ipairs(nested) do
						if child:IsA("BasePart") then parts += 1 end
						if child:IsA("Model") then models += 1 end
						if child:IsA("WorldModel") then worldModels += 1 end
					end
					local vp, vs = obj.AbsolutePosition, obj.AbsoluteSize
					local hasCamera = false; pcall(function() hasCamera = obj.CurrentCamera ~= nil end)
					viewportSamples[#viewportSamples + 1] = obj.Name .. "[parts=" .. parts .. ",models=" .. models .. ",worldModels=" .. worldModels .. ",camera=" .. tostring(hasCamera) .. ",pos=" .. math.floor(vp.X) .. "," .. math.floor(vp.Y) .. ",size=" .. math.floor(vs.X) .. "x" .. math.floor(vs.Y) .. "]"
				end
				if uiBoard.isTileCandidate(obj, screen) then
					local p, z = obj.AbsolutePosition, obj.AbsoluteSize
					candidates[#candidates + 1] = {obj = obj, x = p.X + z.X / 2, y = p.Y + z.Y / 2, w = z.X, h = z.Y, color = uiBoard.colorOf(obj)}
				end
			end
			local classSummary = {}
			for _, className in ipairs({"Frame", "ImageLabel", "ImageButton", "TextButton", "TextLabel", "CanvasGroup", "ScrollingFrame", "ViewportFrame"}) do
				if classCounts[className] then classSummary[#classSummary + 1] = className .. "=" .. classCounts[className] end
			end
			screenStats[#screenStats + 1] = screen.Name .. ":gui=" .. #descendants .. ",squareCandidates=" .. #candidates
				.. ",classes=" .. table.concat(classSummary, ",")
				.. (#viewportSamples > 0 and (",viewports=" .. table.concat(viewportSamples, " || ")) or "")
			local groups = {}
			for _, rec in ipairs(candidates) do
				local g
				for _, prior in ipairs(groups) do
					if math.abs(rec.w - prior.w) <= math.max(4, prior.w * 0.12)
						and math.abs(rec.h - prior.h) <= math.max(4, prior.h * 0.12) then g = prior; break end
				end
				if not g then g = {w = rec.w, h = rec.h, items = {}}; groups[#groups + 1] = g end
				g.items[#g.items + 1] = rec
			end
			for _, group in ipairs(groups) do
				local grid = uiBoard.evaluateGrid(screen, group.items)
				if grid then
					local name = "ScreenUI:" .. screen.Name .. ":" .. tostring(math.floor(grid.left)) .. ":" .. tostring(math.floor(grid.top))
					local wrapper = {__caUIBoard = true, Name = name, id = name, screenGui = screen, screenObjects = descendants,
						cells = grid.cells, left = grid.left, top = grid.top, cellW = grid.cellW, cellH = grid.cellH,
						score = grid.score, foundCells = grid.found, checker = grid.checker, objectsAt = tick()}
					wrapper.GetFullName = function(self) return self.Name end
					found[#found + 1] = wrapper
				end
			end
			-- Named container adapter for chess UIs that render the board as one 8x8
			-- surface instead of 64 separate square GuiObjects. This specifically supports
			-- Board + Squares(CanvasGroup) layouts such as the structure reported by the user.
			-- CanvasGroup is a GuiObject and its descendants remain discoverable, but it is
			-- not itself a square tile; use the verified square container bounds as geometry.
			if #found == screenFoundStart then
				local namedCandidates = {}
				for _, boardObj in ipairs(descendants) do
					local boardName = string.lower(tostring(boardObj.Name or ""))
					if boardObj:IsA("Frame") and (boardName == "board" or boardName == "chessboard" or boardName == "boardframe")
						and uiBoard.isGuiVisible(boardObj, screen) then
						local bp, bz = boardObj.AbsolutePosition, boardObj.AbsoluteSize
						local cam = workspace.CurrentCamera
						local viewport = cam and cam.ViewportSize or Vector2.new(4096, 4096)
						local ratio = bz.X / math.max(1, bz.Y)
						local dimensionOK = bz.X >= 180 and bz.Y >= 180
							and bz.X <= viewport.X * 0.92 and bz.Y <= viewport.Y * 1.60
						local shapeOK = ratio >= 0.88 and ratio <= 1.12
						if dimensionOK and shapeOK then
							local squaresObj, coordsObj, overlapScore = nil, nil, 0
							for _, child in ipairs(descendants) do
								local childName = string.lower(tostring(child.Name or ""))
								if child:IsA("GuiObject") and uiBoard.isGuiVisible(child, screen) then
									local cp, cz = child.AbsolutePosition, child.AbsoluteSize
									local overlapX = math.max(0, math.min(bp.X + bz.X, cp.X + cz.X) - math.max(bp.X, cp.X))
									local overlapY = math.max(0, math.min(bp.Y + bz.Y, cp.Y + cz.Y) - math.max(bp.Y, cp.Y))
									local overlap = (overlapX * overlapY) / math.max(1, bz.X * bz.Y)
									if childName == "squares" and overlap >= 0.72 then
										if not squaresObj or overlap > overlapScore then squaresObj, overlapScore = child, overlap end
									elseif (childName == "coords" or childName == "coordinates") and overlap >= 0.05 then
										coordsObj = child
									end
								end
							end
							-- Require a co-located Squares layer to avoid accepting ordinary square panels.
							if squaresObj then
								local cells = {}
								for r = 1, 8 do
									cells[r] = {}
									for c = 1, 8 do cells[r][c] = {virtual = true} end
								end
								local name = "ScreenUIContainer:" .. screen.Name .. ":" .. tostring(math.floor(bp.X)) .. ":" .. tostring(math.floor(bp.Y))
								local wrapper = {
									__caUIBoard = true, Name = name, id = name, screenGui = screen,
									 screenObjects = descendants, cells = cells,
									 left = bp.X, top = bp.Y, cellW = bz.X / 8, cellH = bz.Y / 8,
									 score = 720 + overlapScore * 100, foundCells = 64, checker = nil,
									 geometryContainer = boardObj, squaresContainer = squaresObj, coordsContainer = coordsObj,
									 geometryMode = "named-Board+Squares-CanvasGroup", objectsAt = tick()
									}
								wrapper.GetFullName = function(self) return self.Name end
								found[#found + 1] = wrapper
								namedCandidates[#namedCandidates + 1] = boardObj.Name .. ":" .. tostring(math.floor(bz.X)) .. "x" .. tostring(math.floor(bz.Y)) .. ":Squares=" .. squaresObj.ClassName
							end
						end
					end
				end
				if #namedCandidates > 0 then
					screenStats[#screenStats + 1] = "namedBoardAdapter=" .. table.concat(namedCandidates, ",")
				end
			end
			-- Fallback for a single square board image with separate piece UI objects.
			if #found == screenFoundStart then
				for _, obj in ipairs(descendants) do
					if (obj:IsA("ImageLabel") or obj:IsA("ImageButton")) and uiBoard.isGuiVisible(obj, screen) then
						local low = string.lower(obj.Name)
						local hasBoardName = string.find(low, "board", 1, true) or string.find(low, "chess", 1, true)
						local p, z = obj.AbsolutePosition, obj.AbsoluteSize
						local ratio = z.X / math.max(1, z.Y)
						if hasBoardName and z.X >= 180 and z.Y >= 180 and ratio >= 0.9 and ratio <= 1.1 then
							local cells = {}
							for r = 1, 8 do
								cells[r] = {}
								for c = 1, 8 do
									local center = Vector2.new(p.X + (c - 0.5) * z.X / 8, p.Y + (r - 0.5) * z.Y / 8)
									cells[r][c] = {obj = obj, pos = Vector3.new(center.X, center.Y, 0), center = center, virtual = true}
								end
							end
							local name = "ScreenUIImage:" .. screen.Name .. ":" .. tostring(math.floor(p.X)) .. ":" .. tostring(math.floor(p.Y))
							local wrapper = {__caUIBoard = true, Name = name, id = name, screenGui = screen, screenObjects = descendants,
								cells = cells, left = p.X, top = p.Y, cellW = z.X / 8, cellH = z.Y / 8,
								score = 550, foundCells = 64, checker = 0, backgroundImage = obj, objectsAt = tick()}
							wrapper.GetFullName = function(self) return self.Name end
							found[#found + 1] = wrapper
							break
						end
					end
				end
			end
		end
	end
	-- Cross-ScreenGui fallback. A number of games split the board frame,
	-- square layer, coordinates, and piece sprites into separate ScreenGuis.
	-- Pair them by visible geometry, not by shared ancestry alone.
	local crossLayerDiag = "crossLayer=not-needed"
	if #found == 0 then
		local globalObjects = uiBoard.collectScreenObjects(screens)
		local boardCandidates, squareCandidates = {}, {}
		for _, obj in ipairs(globalObjects) do
			if uiBoard.isGuiVisibleAny(obj) and obj:IsA("GuiObject") then
				local low = string.lower(tostring(obj.Name or ""))
				local p, z = obj.AbsolutePosition, obj.AbsoluteSize
				local ratio = z.X / math.max(1, z.Y)
				if (low == "board" or low == "chessboard" or low == "boardframe")
					and z.X >= 160 and z.Y >= 160 and ratio >= 0.84 and ratio <= 1.16 then
					boardCandidates[#boardCandidates + 1] = obj
				elseif low == "squares" or low == "board_squares" or low == "chesssquares" or low == "tiles" then
					if z.X >= 120 and z.Y >= 120 and ratio >= 0.80 and ratio <= 1.20 then
						squareCandidates[#squareCandidates + 1] = obj
					end
				end
			end
		end
		local bestPair, bestPairScore = nil, -math.huge
		local pairNotes = {}
		for _, boardObj in ipairs(boardCandidates) do
			local bp, bz = boardObj.AbsolutePosition, boardObj.AbsoluteSize
			local bestSquares, bestOverlap = nil, 0
			for _, squaresObj in ipairs(squareCandidates) do
				if squaresObj ~= boardObj then
					local cp, cz = squaresObj.AbsolutePosition, squaresObj.AbsoluteSize
					local ox = math.max(0, math.min(bp.X + bz.X, cp.X + cz.X) - math.max(bp.X, cp.X))
					local oy = math.max(0, math.min(bp.Y + bz.Y, cp.Y + cz.Y) - math.max(bp.Y, cp.Y))
					local overlap = (ox * oy) / math.max(1, bz.X * bz.Y)
					local centerError = (Vector2.new(cp.X + cz.X / 2, cp.Y + cz.Y / 2)
						- Vector2.new(bp.X + bz.X / 2, bp.Y + bz.Y / 2)).Magnitude
					if overlap > bestOverlap then bestOverlap, bestSquares = overlap, squaresObj end
					local score = overlap * 100 - centerError * 0.05
					if overlap >= 0.55 and score > bestPairScore then
						local boardScreen = uiBoard.getScreenGui(boardObj)
						if boardScreen then
							bestPair = {board = boardObj, squares = squaresObj, boardScreen = boardScreen, overlap = overlap}
							bestPairScore = score
						end
					end
				end
			end
			local boardScreen = uiBoard.getScreenGui(boardObj)
			pairNotes[#pairNotes + 1] = boardObj:GetFullName() .. "[" .. boardObj.ClassName .. "]="
				.. tostring(math.floor(bz.X)) .. "x" .. tostring(math.floor(bz.Y)) .. ",SquaresBest="
				.. tostring(bestSquares and bestSquares:GetFullName() or "none") .. ",overlap=" .. string.format("%.2f", bestOverlap)
				.. ",screen=" .. tostring(boardScreen and boardScreen.Name or "none")
		end
		if bestPair then
			local boardObj, squaresObj = bestPair.board, bestPair.squares
			local bp, bz = boardObj.AbsolutePosition, boardObj.AbsoluteSize
			local coordsObj, coordsOverlap = nil, 0
			for _, obj in ipairs(globalObjects) do
				local low = string.lower(tostring(obj.Name or ""))
				if (low == "coords" or low == "coordinates") and obj:IsA("GuiObject") and uiBoard.isGuiVisibleAny(obj) then
					local cp, cz = obj.AbsolutePosition, obj.AbsoluteSize
					local ox = math.max(0, math.min(bp.X + bz.X, cp.X + cz.X) - math.max(bp.X, cp.X))
					local oy = math.max(0, math.min(bp.Y + bz.Y, cp.Y + cz.Y) - math.max(bp.Y, cp.Y))
					local overlap = (ox * oy) / math.max(1, bz.X * bz.Y)
					if overlap > coordsOverlap then coordsObj, coordsOverlap = obj, overlap end
				end
			end
			local cells = {}
			for r = 1, 8 do
				cells[r] = {}
				for c = 1, 8 do cells[r][c] = {virtual = true} end
			end
			local name = "ScreenUIGlobalBoard:" .. boardObj:GetFullName() .. ":" .. tostring(math.floor(bp.X)) .. ":" .. tostring(math.floor(bp.Y))
			local wrapper = {
				__caUIBoard = true, Name = name, id = name, screenGui = bestPair.boardScreen,
				screenGuis = screens, screenObjects = globalObjects, cells = cells,
				left = bp.X, top = bp.Y, cellW = bz.X / 8, cellH = bz.Y / 8,
				score = 850 + bestPair.overlap * 100, foundCells = 64, checker = nil,
				geometryContainer = boardObj, squaresContainer = squaresObj, coordsContainer = coordsObj,
				geometryMode = "cross-ScreenGui-Board+Squares", crossScreen = true, objectsAt = tick()
			}
			wrapper.GetFullName = function(self) return self.Name end
			found[#found + 1] = wrapper
			crossLayerDiag = "crossLayerAdapter=accepted;overlap=" .. string.format("%.2f", bestPair.overlap)
				.. ";boardScreen=" .. bestPair.boardScreen.Name
				.. ";squaresScreen=" .. tostring(uiBoard.getScreenGui(squaresObj) and uiBoard.getScreenGui(squaresObj).Name or "none")
				.. ";globalObjects=" .. #globalObjects
		else
			crossLayerDiag = "crossLayerAdapter=not-accepted;boards=" .. #boardCandidates .. ";squares=" .. #squareCandidates
				.. ";pairs=" .. table.concat(pairNotes, " || ")
		end
	end
	table.sort(found, function(a, b) return a.score > b.score end)
	uiBoard.cache, uiBoard.cacheAt = found, tick()
	uiBoard.report = "UI discovery: screens=" .. #screens .. "; boards=" .. #found .. "; " .. table.concat(screenStats, " | ") .. "; " .. crossLayerDiag
	if #found == 0 then
		local visualSamples = {}
		for _, screen in ipairs(screens) do
			local ok, desc = pcall(function() return screen:GetDescendants() end)
			if ok then
				for _, obj in ipairs(desc) do
					if #visualSamples >= 8 then break end
					if obj:IsA("ImageLabel") or obj:IsA("ImageButton") or obj:IsA("Frame") then
						if uiBoard.isGuiVisible(obj, screen) then
							local p, z = obj.AbsolutePosition, obj.AbsoluteSize
						local image = ""
						pcall(function() if obj:IsA("ImageLabel") or obj:IsA("ImageButton") then image = obj.Image end end)
						if z.X >= 100 and z.Y >= 100 then visualSamples[#visualSamples + 1] = obj.Name .. "[" .. obj.ClassName .. "]@" .. math.floor(p.X) .. "," .. math.floor(p.Y) .. "/" .. math.floor(z.X) .. "x" .. math.floor(z.Y) .. "/" .. tostring(image) end
						end
					end
				end
			end
		end
		local containerSamples = {}
		for _, screen in ipairs(screens) do
			local ok, desc = pcall(function() return screen:GetDescendants() end)
			if ok then
				for _, obj in ipairs(desc) do
					local low = string.lower(tostring(obj.Name or ""))
					if low == "board" or low == "chessboard" or low == "squares" or low == "coords" then
						if obj:IsA("GuiObject") then
							local p, z = obj.AbsolutePosition, obj.AbsoluteSize
							local owner = uiBoard.getScreenGui(obj)
							containerSamples[#containerSamples + 1] = obj.Name .. "[" .. obj.ClassName .. "]@" .. math.floor(p.X) .. "," .. math.floor(p.Y) .. "/" .. math.floor(z.X) .. "x" .. math.floor(z.Y) .. ",screen=" .. tostring(owner and owner.Name or "none")
						end
					end
				end
			end
		end
		uiBoard.report ..= "; no complete 8x8 GUI grid, verified Board+Squares container, or named board image found; namedContainers="
			.. table.concat(containerSamples, " || ") .. "; large visuals=" .. table.concat(visualSamples, " || ")
	end
	return found
end

function uiBoard.active(choice, force)
	local list = uiBoard.screenCandidates(force)
	if #list == 0 then lastDiscoveryReport = uiBoard.report; return nil, "screen UI board not found", 0 end
	if choice then
		for _, item in ipairs(list) do if item.id == choice or item.Name == choice then return item, "screen UI selected", #list end end
	end
	return list[1], "screen UI board", #list
end

function uiBoard.runtimeInventory()
	local lines, allLarge = {}, {}
	local playerGui = player:FindFirstChildOfClass("PlayerGui") or player:FindFirstChild("PlayerGui")
	local roots = {}
	if playerGui then roots[#roots + 1] = {label = "PlayerGui", root = playerGui} end
	roots[#roots + 1] = {label = "Workspace", root = workspace}
	for _, entry in ipairs(roots) do
		local ok, descendants = pcall(function() return entry.root:GetDescendants() end)
		if not ok or type(descendants) ~= "table" then
			lines[#lines + 1] = entry.label .. ":descendants unavailable"
		else
			local counts = {ScreenGui = 0, ViewportFrame = 0, SurfaceGui = 0, BillboardGui = 0, WorldModel = 0}
			local samples = {}
			for _, obj in ipairs(descendants) do
				if counts[obj.ClassName] ~= nil then counts[obj.ClassName] += 1 end
				if (obj:IsA("ViewportFrame") or obj:IsA("SurfaceGui") or obj:IsA("BillboardGui")) and #samples < 10 then
					local extra = ""
					if obj:IsA("ViewportFrame") then
						local partCount, modelCount, wmCount, cameraSet = 0, 0, 0, false
						local okChildren, children = pcall(function() return obj:GetDescendants() end)
						if okChildren then
							for _, child in ipairs(children) do
								if child:IsA("BasePart") then partCount += 1 end
								if child:IsA("Model") then modelCount += 1 end
								if child:IsA("WorldModel") then wmCount += 1 end
							end
						end
						pcall(function() cameraSet = obj.CurrentCamera ~= nil end)
						extra = ",parts=" .. partCount .. ",models=" .. modelCount .. ",worldModels=" .. wmCount .. ",camera=" .. tostring(cameraSet)
					elseif obj:IsA("SurfaceGui") or obj:IsA("BillboardGui") then
						local adornee = nil; pcall(function() adornee = obj.Adornee end)
						extra = ",adornee=" .. (adornee and adornee:GetFullName() or "nil")
					end
					local pos, size = Vector2.zero, Vector2.zero
					pcall(function() pos, size = obj.AbsolutePosition, obj.AbsoluteSize end)
					samples[#samples + 1] = obj.Name .. "[" .. obj.ClassName .. "]@" .. tostring(obj.Parent and obj.Parent.Name or "?")
						.. ",pos=" .. math.floor(pos.X) .. "," .. math.floor(pos.Y) .. ",size=" .. math.floor(size.X) .. "x" .. math.floor(size.Y) .. extra
				end
				if obj:IsA("GuiObject") and #allLarge < 14 then
					local pos, size = obj.AbsolutePosition, obj.AbsoluteSize
					if size.X >= 120 and size.Y >= 120 then
						local detail = obj.Name .. "[" .. obj.ClassName .. "]@" .. math.floor(pos.X) .. "," .. math.floor(pos.Y)
							.. "/" .. math.floor(size.X) .. "x" .. math.floor(size.Y)
						if obj:IsA("ImageLabel") or obj:IsA("ImageButton") then
							local image = ""; pcall(function() image = obj.Image end)
							detail ..= "/image=" .. string.sub(tostring(image), 1, 90)
						end
						allLarge[#allLarge + 1] = entry.label .. ":" .. detail
					end
				end
			end
			lines[#lines + 1] = entry.label .. ": ScreenGui=" .. counts.ScreenGui .. ", ViewportFrame=" .. counts.ViewportFrame
				.. ", SurfaceGui=" .. counts.SurfaceGui .. ", BillboardGui=" .. counts.BillboardGui .. ", WorldModel=" .. counts.WorldModel
				.. (#samples > 0 and (" | containers=" .. table.concat(samples, " || ")) or " | containers=none")
		end
	end
	if #allLarge > 0 then lines[#lines + 1] = "LargeGuiObjects=" .. table.concat(allLarge, " || ") end
	return table.concat(lines, "\n")
end

function uiBoard.parseCoordinates(wrapper)
	local rankByRow, fileByCol = {}, {}
	local labels = wrapper.screenObjects or wrapper.screenGui:GetDescendants()
	for _, obj in ipairs(labels) do
		if obj:IsA("TextLabel") or obj:IsA("TextButton") or obj:IsA("TextBox") then
			if uiBoard.isVisibleForWrapper(obj, wrapper) then
				local text = string.lower((uiBoard.readText(obj) or ""):gsub("%s+", ""))
				local p, z = obj.AbsolutePosition, obj.AbsoluteSize
				local cx, cy = p.X + z.X / 2, p.Y + z.Y / 2
				if #text == 1 and text:match("[1-8]") then
					local ri = math.floor((cy - wrapper.top) / wrapper.cellH) + 1
					if ri >= 1 and ri <= 8 and (cx <= wrapper.left + wrapper.cellW * 0.28 or cx >= wrapper.left + wrapper.cellW * 7.72) then rankByRow[ri] = tonumber(text) end
				elseif #text == 1 and text:match("[a-h]") then
					local ci = math.floor((cx - wrapper.left) / wrapper.cellW) + 1
					if ci >= 1 and ci <= 8 and (cy <= wrapper.top + wrapper.cellH * 0.32 or cy >= wrapper.top + wrapper.cellH * 7.68) then fileByCol[ci] = text end
				end
			end
		end
	end
	local function direction(values, minCount)
		local indexes = {}
		for i = 1, 8 do if values[i] ~= nil then indexes[#indexes + 1] = i end end
		if #indexes < minCount then return nil end
		local first, second = indexes[1], indexes[2]
		local delta = (values[second] > values[first]) and 1 or -1
		local anchor = values[first] - (first - 1) * delta
		if anchor ~= 1 and anchor ~= 8 and anchor ~= "a" and anchor ~= "h" then return nil end
		for _, i in ipairs(indexes) do
			local expected = anchor + (i - 1) * delta
			if values[i] ~= expected then return nil end
		end
		return anchor, delta
	end
	local rankAnchor, rankDelta = direction(rankByRow, 4)
	local fileAsNumbers = {}
	for i, value in pairs(fileByCol) do fileAsNumbers[i] = string.byte(value) - 96 end
	local fileAnchor, fileDelta = direction(fileAsNumbers, 4)
	local rankTop = rankAnchor
	local fileLeft = fileAnchor and string.char(96 + fileAnchor) or nil
	local confirmed = rankAnchor ~= nil and fileAnchor ~= nil
	if confirmed then
		return {rankTop = rankTop, fileLeft = fileLeft, flipRows = rankTop == 8, flipCols = fileLeft == "h", confirmed = true,
			how = "GUI coordinate labels: top rank " .. rankTop .. ", left file " .. fileLeft, source = "text-labels"}
	end

	-- Fallback: some chess UIs expose their logical squares as S1..S64 under
	-- Squares(CanvasGroup), while the visible coordinate TextLabels are absent,
	-- clipped, or not readable on mobile. Verify every square's physical center
	-- against the expected row-major a1..h8 sequence before trusting orientation.
	local squares = wrapper.squaresContainer
	if squares and squares.Parent then
		local byIndex, count = {}, 0
		local ok, descendants = pcall(function() return squares:GetDescendants() end)
		if ok then
			for _, obj in ipairs(descendants) do
				local idx = tonumber(string.match(tostring(obj.Name or ""), "^S(%d+)$"))
				if idx and idx >= 1 and idx <= 64 and obj:IsA("GuiObject")
					and uiBoard.isVisibleForWrapper(obj, wrapper) then
					local p, z = obj.AbsolutePosition, obj.AbsoluteSize
					local cx, cy = p.X + z.X / 2, p.Y + z.Y / 2
					local screenCol = math.floor((cx - wrapper.left) / math.max(1, wrapper.cellW)) + 1
					local screenRow = math.floor((cy - wrapper.top) / math.max(1, wrapper.cellH)) + 1
					if screenRow >= 1 and screenRow <= 8 and screenCol >= 1 and screenCol <= 8 and not byIndex[idx] then
						local centerX = wrapper.left + (screenCol - 0.5) * wrapper.cellW
						local centerY = wrapper.top + (screenRow - 0.5) * wrapper.cellH
						local dx = math.abs(cx - centerX) / math.max(1, wrapper.cellW)
						local dy = math.abs(cy - centerY) / math.max(1, wrapper.cellH)
						if dx <= 0.22 and dy <= 0.22 and z.X >= wrapper.cellW * 0.70 and z.Y >= wrapper.cellH * 0.70
							and z.X <= wrapper.cellW * 1.30 and z.Y <= wrapper.cellH * 1.30 then
							byIndex[idx] = {row = screenRow, col = screenCol, obj = obj}
							count += 1
						end
					end
				end
			end
		end
		if count == 64 then
			local matches = {}
			for _, flipRows in ipairs({false, true}) do
				for _, flipCols in ipairs({false, true}) do
					local exact = true
					for idx = 1, 64 do
						local item = byIndex[idx]
						local rank = math.floor((idx - 1) / 8) + 1
						local file = ((idx - 1) % 8) + 1
						local expectedRow = flipRows and (9 - rank) or rank
						local expectedCol = flipCols and (9 - file) or file
						if not item or item.row ~= expectedRow or item.col ~= expectedCol then exact = false; break end
					end
					if exact then matches[#matches + 1] = {flipRows = flipRows, flipCols = flipCols} end
				end
			end
			if #matches == 1 then
				local m = matches[1]
				local rTop = m.flipRows and 8 or 1
				local fLeft = m.flipCols and "h" or "a"
				return {rankTop = rTop, fileLeft = fLeft, flipRows = m.flipRows, flipCols = m.flipCols,
					confirmed = true, source = "square-index-geometry",
					how = "verified S1-S64 geometry: S1=" .. (m.flipRows and "a1-screen-bottom" or "a1-screen-top")
						.. ", S64=h8; row-major mapping uniquely matched all 64 square centers"}
			end
		end
	end
	return {rankTop = nil, fileLeft = nil, flipRows = false, flipCols = false, confirmed = false,
		how = "GUI coordinate labels incomplete; S1-S64 square geometry did not uniquely confirm orientation", source = "unconfirmed"}
end

function uiBoard.clockValue(text)
	if type(text) ~= "string" then return nil end
	local h, mm, ss = text:match("(%d+):(%d%d):(%d%d)")
	if h and mm and ss then return tonumber(h) * 3600 + tonumber(mm) * 60 + tonumber(ss) end
	local m, sec = text:match("(%d+):(%d%d)")
	if m and sec then return tonumber(m) * 60 + tonumber(sec) end
	return nil
end

function uiBoard.scan(wrapper)
	if not wrapper or not wrapper.__caUIBoard or not wrapper.screenGui or not wrapper.screenGui.Parent then
		lastTableScanReason = "UI board container disappeared; refresh UI board discovery."
		return nil
	end
	local screen = wrapper.screenGui
	local tiles, tileSet = {}, {}
	for r = 1, 8 do
		tiles[r] = {}
		for c = 1, 8 do
			local rec = wrapper.cells[r][c]
			local center, tileObject, virtual = nil, nil, false
			if rec and rec.virtual and wrapper.backgroundImage and wrapper.backgroundImage.Parent then
				local p, z = wrapper.backgroundImage.AbsolutePosition, wrapper.backgroundImage.AbsoluteSize
				center = Vector2.new(p.X + (c - 0.5) * z.X / 8, p.Y + (r - 0.5) * z.Y / 8)
				tileObject, virtual = wrapper.backgroundImage, true
			elseif rec and rec.obj and rec.obj.Parent then
				local p, z = rec.obj.AbsolutePosition, rec.obj.AbsoluteSize
				center = Vector2.new(p.X + z.X / 2, p.Y + z.Y / 2)
				tileObject, virtual = rec.obj, rec.virtual == true
			else
				-- Fill a small number of absent GUI tile objects from the verified 8x8 geometry.
				center = Vector2.new(wrapper.left + (c - 0.5) * wrapper.cellW, wrapper.top + (r - 0.5) * wrapper.cellH)
				virtual = true
			end
			tiles[r][c] = {obj = tileObject, pos = Vector3.new(center.X, center.Y, 0), center = center, virtual = virtual}
			if tileObject then tileSet[tileObject] = true end
		end
	end
	local coords = uiBoard.parseCoordinates(wrapper)
	local orientKey = wrapper.Name
	local rec = orientStore[orientKey]
	if coords.confirmed then
		if not rec then rec = {userRows = false, userCols = false}; orientStore[orientKey] = rec end
		rec.flipRows, rec.flipCols, rec.confirmed, rec.how = coords.flipRows, coords.flipCols, true, coords.how
	elseif not rec then
		rec = {flipRows = false, flipCols = false, userRows = false, userCols = false, confirmed = false, how = coords.how}
		orientStore[orientKey] = rec
	end
	local raw = {}
	for r = 1, 8 do raw[r] = {} end
	local collisions, unknown, samples, pieceCount = 0, {}, {}, 0
	local assetMap = env.__CAUIPieceMap
	if type(assetMap) ~= "table" then assetMap = {}; env.__CAUIPieceMap = assetMap end
	local autoAssetMap = env.__CAUIPieceMapAuto
	if type(autoAssetMap) ~= "table" then autoAssetMap = {}; env.__CAUIPieceMapAuto = autoAssetMap end
	local boundsRight = wrapper.left + wrapper.cellW * 8
	local boundsBottom = wrapper.top + wrapper.cellH * 8
	local objects = wrapper.screenObjects or screen:GetDescendants()
	local staleObjects = (tick() - (wrapper.objectsAt or 0)) > 1.2
	if staleObjects then
		if wrapper.screenGuis then
			local fresh = uiBoard.collectScreenObjects(wrapper.screenGuis)
			if #fresh > 0 then wrapper.screenObjects, objects, wrapper.objectsAt = fresh, fresh, tick() end
		else
			local ok, fresh = pcall(function() return screen:GetDescendants() end)
			if ok then wrapper.screenObjects, objects, wrapper.objectsAt = fresh, fresh, tick() end
		end
	end
	local candidateByCell = {}
	local pieceLayerObjects, visualCandidates = 0, 0
	local function cellKey(row, col) return tostring(row) .. "," .. tostring(col) end
	for _, obj in ipairs(objects) do
		if obj:IsA("GuiObject") and uiBoard.isVisibleForWrapper(obj, wrapper) then
			local flags, path, inPieces, excluded, inShades = uiBoard.pathInfo(obj, wrapper.geometryContainer)
			local inBoardTree = wrapper.geometryContainer and uiBoard.isDescendantOf(obj, wrapper.geometryContainer)
			if inPieces then pieceLayerObjects += 1 end
			-- Ignore background artwork, coordinate labels, highlights and tutorial overlays.
			-- Piece candidates must belong to the board's Pieces layer; this prevents the
			-- previous false positives from Floater and File2 coordinate labels.
			if (inPieces or (inBoardTree and (uiBoard.attr(obj, {"PieceType", "ChessPieceType", "PieceColor", "Side"}) ~= nil))) and not excluded then
				local p, z = obj.AbsolutePosition, obj.AbsoluteSize
				local cx, cy = p.X + z.X / 2, p.Y + z.Y / 2
				local inside = cx >= wrapper.left and cx <= boundsRight and cy >= wrapper.top and cy <= boundsBottom
				local hasImage, imageValue = false, nil
				if obj:IsA("ImageLabel") or obj:IsA("ImageButton") then
					pcall(function() imageValue = obj.Image end)
					hasImage = type(imageValue) == "string" and imageValue ~= ""
				end
				local objText = uiBoard.readText(obj) or ""
				local compactText = string.lower((objText:gsub("%s+", "")))
				local hasText = getPieceType(compactText) ~= nil
					or (inPieces and #compactText == 1 and string.find("pnbrqk", compactText, 1, true) ~= nil)
					or string.find(objText, "♔", 1, true) ~= nil or string.find(objText, "♕", 1, true) ~= nil
					or string.find(objText, "♖", 1, true) ~= nil or string.find(objText, "♗", 1, true) ~= nil
					or string.find(objText, "♘", 1, true) ~= nil or string.find(objText, "♙", 1, true) ~= nil
					or string.find(objText, "♚", 1, true) ~= nil or string.find(objText, "♛", 1, true) ~= nil
					or string.find(objText, "♜", 1, true) ~= nil or string.find(objText, "♝", 1, true) ~= nil
					or string.find(objText, "♞", 1, true) ~= nil or string.find(objText, "♟", 1, true) ~= nil
				local hasPieceAttr = uiBoard.attr(obj, {"PieceType", "ChessPieceType", "PieceColor", "Side", "Team"}) ~= nil
				local sizeOK = z.X >= wrapper.cellW * 0.12 and z.Y >= wrapper.cellH * 0.12
					and z.X <= wrapper.cellW * 2.45 and z.Y <= wrapper.cellH * 2.55
				if inside and sizeOK and (hasImage or hasText or hasPieceAttr) then
					local sx = math.floor((cx - wrapper.left) / wrapper.cellW) + 1
					local sy = math.floor((cy - wrapper.top) / wrapper.cellH) + 1
					if sx >= 1 and sx <= 8 and sy >= 1 and sy <= 8 then
						local data = uiBoard.imageData(obj)
						local rawType, rawSide, asset, joined, txt = uiBoard.pieceInfo(obj, screen, assetMap, nil, inPieces)
						local transparency = data.transparency or 0
						if hasImage and transparency < 0.92 then
							visualCandidates += 1
							local score = (hasImage and 12 or 0) + (rawType and 45 or 0) + (rawSide and 35 or 0)
								+ (hasPieceAttr and 20 or 0) + (inPieces and 15 or 0)
								- (inShades and 12 or 0) - transparency * 18
							local recCandidate = {obj = obj, row = sy, col = sx, pType = rawType, side = rawSide,
								asset = asset, data = data, path = joined or path, text = txt, score = score,
								inPieces = inPieces, inShades = inShades, area = z.X * z.Y}
							local key = cellKey(sy, sx)
							candidateByCell[key] = candidateByCell[key] or {}
							table.insert(candidateByCell[key], recCandidate)
						end
				end
			end
		end
	end
	end
	-- Select one visual per square before using tint. This excludes decorative layer duplicates
	-- and gives ImageColor3 clustering only the likely foreground piece sprites.
	local bestByCell = {}
	for key, list in pairs(candidateByCell) do
		for _, candidate in ipairs(list) do
			local rawType, rawSide = uiBoard.pieceInfo(candidate.obj, screen, assetMap, nil, candidate.inPieces == true)
			candidate.pType, candidate.side = rawType, rawSide
			candidate.score = (rawType and 65 or 0) + (rawSide and 45 or 0)
				+ (candidate.data and candidate.data.assetId and 12 or 0) + (candidate.inShades and -28 or 28)
				+ math.min(8, candidate.area / math.max(1, wrapper.cellW * wrapper.cellH))
				- ((candidate.data and candidate.data.transparency or 0) * 18)
		end
		table.sort(list, function(a, b) return a.score > b.score end)
		bestByCell[key] = list[1]
	end
	-- A clear pair of tint populations can identify sides. A default-white tint shared
	-- by every asset is not evidence, so it is deliberately ignored.
	local tintDark, tintLight = 0, 0
	local tintMin, tintMax = 1, 0
	local tintValues = {}
	for _, candidate in pairs(bestByCell) do
		local value = candidate.data and candidate.data.brightness
		if value then
			tintValues[#tintValues + 1] = value
			tintMin = math.min(tintMin, value); tintMax = math.max(tintMax, value)
			if value <= 0.30 then tintDark += 1 elseif value >= 0.78 then tintLight += 1 end
		end
	end
	local tintReliable = tintDark >= 2 and tintLight >= 2 and (tintDark + tintLight) >= math.max(6, #tintValues * 0.55)
	local function candidateTintSide(candidate)
		-- ImageColor3 is only a multiplicative tint, not proof of the underlying piece side.
		-- Require an explicit opt-in before using tint clusters as a side classifier.
		if env.__CAUIUseTintForSide ~= true then return nil end
		local brightness = candidate.data and candidate.data.brightness
		if not tintReliable or not brightness then return nil end
		if brightness <= 0.30 then return "Black" end
		if brightness >= 0.78 then return "White" end
		return nil
	end
	-- Safe auto-calibration: only learn an asset-to-piece map when a complete, exact
	-- initial chess position (all 32 pieces) is visible and coordinate labels confirm
	-- the board orientation. No IDs are guessed from an arbitrary mid-game position.
	local calibrationNote = (env.__CAUIAllowOpeningCalibration == true)
		and "opening-calibration=armed;waiting-for-verified-standard-start"
		or "opening-calibration=not-armed;enable-only-on-untouched-standard-start"
	if env.__CAUIAllowOpeningCalibration == true and coords.confirmed then
		local occupied, correctSquares = 0, true
		for row = 1, 8 do
			for col = 1, 8 do
				local item = bestByCell[cellKey(row, col)]
				if item then
					occupied += 1
					local logicalRow = coords.flipRows and (9 - row) or row
					local logicalCol = coords.flipCols and (9 - col) or col
					local expected = (logicalRow == 1 or logicalRow == 8 or logicalRow == 2 or logicalRow == 7)
					if not expected or item.inShades or not item.data or not item.data.baseKey then correctSquares = false end
				end
			end
		end
		if occupied == 32 and correctSquares then
			local expectedBack = {"Rook", "Knight", "Bishop", "Queen", "King", "Bishop", "Knight", "Rook"}
			local baseTypes, baseConflicts, fullEntries, fullConflicts = {}, {}, {}, {}
			local exact = true
			for row = 1, 8 do
				for col = 1, 8 do
					local item = bestByCell[cellKey(row, col)]
					local logicalRow = coords.flipRows and (9 - row) or row
					local logicalCol = coords.flipCols and (9 - col) or col
					local expectedType, expectedSide = nil, nil
					if logicalRow == 1 then expectedType, expectedSide = expectedBack[logicalCol], "White"
					elseif logicalRow == 2 then expectedType, expectedSide = "Pawn", "White"
					elseif logicalRow == 7 then expectedType, expectedSide = "Pawn", "Black"
					elseif logicalRow == 8 then expectedType, expectedSide = expectedBack[logicalCol], "Black" end
					if expectedType then
						if not item or not item.data or not item.data.baseKey then exact = false
					else
						local baseKey, fullKey = item.data.baseKey, item.data.fullKey
						if baseTypes[baseKey] and baseTypes[baseKey] ~= expectedType then baseConflicts[baseKey] = true
					else baseTypes[baseKey] = expectedType end
						if fullEntries[fullKey] and (fullEntries[fullKey].type ~= expectedType or fullEntries[fullKey].color ~= expectedSide) then fullConflicts[fullKey] = true
					else fullEntries[fullKey] = {type = expectedType, color = expectedSide, source = "verified-start-position"} end
					end
				elseif item then exact = false end
				end
			end
			local learned, fullLearned = 0, 0
			local pendingBase, pendingFull = {}, {}
			if exact then
				for key, value in pairs(baseTypes) do
					if not baseConflicts[key] then pendingBase[key] = {type = value, source = "verified-start-position"}; learned += 1 end
				end
				for key, value in pairs(fullEntries) do
					if not fullConflicts[key] then pendingFull[key] = value; fullLearned += 1 end
				end
				if learned >= 6 and fullLearned >= 12 then
					local autoMap = env.__CAUIPieceMapAuto
					if type(autoMap) ~= "table" then autoMap = {}; env.__CAUIPieceMapAuto = autoMap end
					local compatible = true
					for key, value in pairs(pendingFull) do
						local old = autoMap[key]
						if old and (old.type ~= value.type or old.color ~= value.color) then compatible = false; break end
					end
					if compatible then
						for key, value in pairs(pendingBase) do
							local old = autoMap[key]
							if old and old.type ~= value.type then compatible = false; break end
						end
					end
					if compatible then
						for key, value in pairs(pendingBase) do if autoMap[key] == nil then autoMap[key] = value end end
						for key, value in pairs(pendingFull) do if autoMap[key] == nil then autoMap[key] = value end end
						calibrationNote = "opening-calibration=verified;32-pieces;orientation=" .. tostring(coords.source or "labels") .. ";type-signatures=" .. learned .. ";type-side-signatures=" .. fullLearned
						env.__CAUIAllowOpeningCalibration = false
						if type(env.__CAUIPieceCalibrationRefresh) == "function" then pcall(env.__CAUIPieceCalibrationRefresh) end
					else
						calibrationNote = "opening-calibration=existing-map-conflict;map-not-overwritten"
					end
				else
					calibrationNote = "opening-calibration=not-safe;unique-type-signatures=" .. learned .. ";unique-type-side-signatures=" .. fullLearned .. ";need-12-type-side-signatures;map-not-written"
				end
			else
				calibrationNote = "opening-calibration=position-candidate-but-signature-conflict;map-not-written"
			end
		elseif occupied > 0 then
			calibrationNote = "opening-calibration=not-standard;occupied-cells=" .. occupied
		end
	elseif env.__CAUIAllowOpeningCalibration == true then
		calibrationNote = "opening-calibration=armed-but-coordinate-labels-not-confirmed;map-not-written"
	end
	local raw, collisions, unknown, samples, pieceCount = {}, 0, {}, {}, 0
	for row = 1, 8 do raw[row] = {} end
	for key, item in pairs(bestByCell) do
		local tintSide = candidateTintSide(item)
		local pType, side, asset, joined, txt = uiBoard.pieceInfo(item.obj, screen, assetMap, tintSide, item.inPieces == true)
		item.pType, item.side = pType, side
		if pType and side then
			pieceCount += 1
			local cur = raw[item.row][item.col]
			if cur then collisions += 1
			else raw[item.row][item.col] = {obj = item.obj, name = item.obj.Name, type = pType, color = side, area = item.area} end
		else
			local desc = uiBoard.describePieceVisual(item.obj, wrapper) .. "|type=" .. tostring(pType) .. "|side=" .. tostring(side)
			if #unknown < 24 then unknown[#unknown + 1] = desc end
			if #samples < 12 then samples[#samples + 1] = desc end
		end
	end
	local unknownTotal = 0
	for _, item in pairs(bestByCell) do
		local pType, side = uiBoard.pieceInfo(item.obj, screen, assetMap, candidateTintSide(item), item.inPieces == true)
		if not (pType and side) then unknownTotal += 1 end
	end
	local inventory = {}
	local piecesRoot, piecesRootClass, piecesRootChildren = nil, "none", 0
	for _, obj in ipairs(objects) do
		if obj.Name == "Pieces" and wrapper.geometryContainer
			and uiBoard.isDescendantOf(obj, wrapper.geometryContainer) then piecesRoot = obj; break end
	end
	if piecesRoot then
		piecesRootClass = piecesRoot.ClassName
		local okChildren, children = pcall(function() return piecesRoot:GetDescendants() end)
		if okChildren then piecesRootChildren = #children end
	end
	local shadeInventory = {}
	if piecesRoot then
		local okPieces, descendants = pcall(function() return piecesRoot:GetDescendants() end)
		if okPieces then
			local seenAssets, included = {}, 0
			-- Report foreground P sprites first; the parallel Shade layer is only a shadow
			-- and must not consume the diagnostic sample budget.
			for _, obj in ipairs(descendants) do
				if (obj:IsA("ImageLabel") or obj:IsA("ImageButton")) and included < 64 then
					local _, _, inPieces, excluded, inShades = uiBoard.pathInfo(obj, wrapper.geometryContainer)
					if inPieces and not inShades and not excluded then
						local detail = uiBoard.describePieceVisual(obj, wrapper)
						inventory[#inventory + 1] = detail
						local data = uiBoard.imageData(obj)
						local key = data.fullKey or data.baseKey or tostring(data.assetId)
						if key then seenAssets[key] = (seenAssets[key] or 0) + 1 end
						included += 1
					end
				end
			end
			local unique = 0
			for _ in pairs(seenAssets) do unique += 1 end
			inventory[#inventory + 1] = "foregroundUniqueImageSignatures=" .. unique .. ",foregroundImageObjects=" .. included
			local shadeIncluded = 0
			for _, obj in ipairs(descendants) do
				if shadeIncluded >= 6 then break end
				if obj:IsA("ImageLabel") or obj:IsA("ImageButton") then
					local _, _, inPieces, excluded, inShades = uiBoard.pathInfo(obj, wrapper.geometryContainer)
					if inPieces and inShades and not excluded then
						shadeInventory[#shadeInventory + 1] = uiBoard.describePieceVisual(obj, wrapper)
						shadeIncluded += 1
					end
				end
			end
		end
	end

	local wSum, bSum, wCnt, bCnt = 0, 0, 0, 0
	for r = 1, 8 do
		for c = 1, 8 do
			local piece = raw[r][c]
			if piece then
				if piece.color == "White" then wSum += r; wCnt += 1 else bSum += r; bCnt += 1 end
			end
		end
	end
	local live = wCnt + bCnt
	if live < 2 or unknownTotal > 0 then
		local detail = (#samples > 0) and table.concat(samples, " || ") or "no identifiable piece GUI objects in Pieces layer"
		local tintReport = "tintSplit=" .. tostring(tintReliable) .. ",dark=" .. tintDark .. ",light=" .. tintLight
			.. ",min=" .. string.format("%.2f", tintMin) .. ",max=" .. string.format("%.2f", tintMax)
		lastTableScanReason = "UI board found (grid=" .. tostring(wrapper.foundCells) .. ", mode=" .. tostring(wrapper.geometryMode or "detected-grid")
			.. ") but piece identity is incomplete: White=" .. wCnt .. ", Black=" .. bCnt .. ", unknown=" .. unknownTotal
			.. ", visualCandidates=" .. visualCandidates .. ", pieceLayerObjects=" .. pieceLayerObjects
			.. ", collisions=" .. collisions .. ", " .. tintReport .. ", " .. calibrationNote
			.. ". Piece samples: " .. detail
			.. ". Pieces root=" .. piecesRootClass .. ",descendants=" .. piecesRootChildren
			.. ",manualMappings=" .. tostring((function() local n=0; for _ in pairs(assetMap) do n+=1 end; return n end)())
			.. ",autoMappings=" .. tostring((function() local n=0; for _ in pairs(autoAssetMap) do n+=1 end; return n end)())
			.. ". Foreground Pieces inventory: " .. (#inventory > 0 and table.concat(inventory, " || ") or "Pieces root not found or no foreground image descendants")
			.. ". Shadow-only samples: " .. (#shadeInventory > 0 and table.concat(shadeInventory, " || ") or "none")
			.. ". Manual mapping format: env.__CAUIPieceMap[assetId]={type='Knight',color='White'}; use only visually confirmed mappings."
		lastDiscoveryReport = uiBoard.report .. " | active=" .. wrapper.Name .. " | " .. lastTableScanReason
		return nil
	end
	local averageWhite = wCnt > 0 and wSum / wCnt or 2
	local averageBlack = bCnt > 0 and bSum / bCnt or 7
	if not coords.confirmed and not rec.userOrientationTouched then
		rec.flipRows = averageWhite > averageBlack
		rec.how = "UI orientation guess from piece ranks; coordinate labels incomplete"
	end
	-- Resolve logical orientation before building the engine board. Keeping the board
	-- and the target-square transform in the same coordinate frame is essential.
	local flipRows = (rec.flipRows ~= rec.userRows)
	local flipCols = (rec.flipCols ~= rec.userCols)
	local board = {}
	for r = 1, 8 do board[r] = {} end
	local whiteCount, blackCount = 0, 0
	for r = 1, 8 do
		for c = 1, 8 do
			local piece = raw[r][c]
			if piece then
				local lr = flipRows and (9 - r) or r
				local lc = flipCols and (9 - c) or c
				board[lr][lc] = {obj = piece.obj, name = piece.name, type = piece.type, color = piece.color}
				if piece.color == "White" then whiteCount += 1 else blackCount += 1 end
			end
		end
	end
	wrapper.clocks = {White = nil, Black = nil}
	-- If coordinate labels are missing, use the detected pawn-side orientation only
	-- as a clock hint; never reverse the logical board because of timer placement.
	local topClockSide = coords.confirmed and (coords.rankTop == 1 and "White" or "Black")
		or (rec.flipRows and "Black" or "White")
	for _, obj in ipairs(objects) do
		local text = uiBoard.readText(obj)
		local value = uiBoard.clockValue(text)
		if value then
			local p, z = obj.AbsolutePosition, obj.AbsoluteSize
			local cx, cy = p.X + z.X / 2, p.Y + z.Y / 2
			if cx >= wrapper.left - wrapper.cellW and cx <= boundsRight + wrapper.cellW then
				if cy < wrapper.top then wrapper.clocks[topClockSide] = obj
				elseif cy > boundsBottom then wrapper.clocks[OPP[topClockSide]] = obj end
			end
		end
	end
	lastTableScanReason = "UI board accepted: " .. wrapper.Name .. "; mode=" .. tostring(wrapper.geometryMode or "detected-grid")
		.. "; container=" .. tostring(wrapper.geometryContainer and wrapper.geometryContainer.Name or "none")
		.. "; squares=" .. tostring(wrapper.squaresContainer and wrapper.squaresContainer.ClassName or "tile-grid")
		.. "; cells=" .. wrapper.foundCells .. "; pieces=" .. live .. "; visuals=" .. visualCandidates .. "; tintSplit=" .. tostring(tintReliable) .. "; calibration=" .. calibrationNote .. "; coordinate labels=" .. tostring(coords.confirmed)
	lastDiscoveryReport = uiBoard.report .. " | active=" .. wrapper.Name .. " | " .. lastTableScanReason
	return board, {tiles = tiles, flipRows = flipRows, flipCols = flipCols, deadCount = 0, offBoard = 0,
		collisions = collisions, collisionDetails = {}, unknownOnBoard = unknown, unknownOff = 0, liveCount = live,
		whiteCount = whiteCount, blackCount = blackCount, sqDist = math.min(wrapper.cellW, wrapper.cellH),
		orientRec = rec, uiBoard = true, screenGui = screen, screenGuis = wrapper.screenGuis}
end

function uiBoard.readClock(wrapper, side)
	local node = wrapper.clocks and wrapper.clocks[side]
	local text = node and uiBoard.readText(node)
	return uiBoard.clockValue(text)
end

function uiBoard.clearArrow()
	if uiBoard.arrowGui then pcall(function() uiBoard.arrowGui:Destroy() end); uiBoard.arrowGui = nil end
end

function uiBoard.showArrow(pieceObj, targetTile, gridInfo)
	uiBoard.clearArrow()
	if not pieceObj or not pieceObj:IsA("GuiObject") or not targetTile then return false end
	local ok, result = pcall(function()
		local pg = player:FindFirstChildOfClass("PlayerGui") or player:FindFirstChild("PlayerGui")
		if not pg then return false end
		local sourcePos, sourceSize = pieceObj.AbsolutePosition, pieceObj.AbsoluteSize
		local p1 = sourcePos + sourceSize / 2
		local p2
		if targetTile.center then
			p2 = targetTile.center
		elseif targetTile:IsA("GuiObject") then
			local targetPos, targetSize = targetTile.AbsolutePosition, targetTile.AbsoluteSize
			p2 = targetPos + targetSize / 2
		else
			return false
		end
		local delta = p2 - p1
		local length = delta.Magnitude
		if length < 8 then return false end
		local gui = Instance.new("ScreenGui")
		gui.Name = "ChessAssistArrowGui"
		gui.ResetOnSpawn = false
		gui.DisplayOrder = 100000
		gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
		-- Match the ScreenGui that owns the piece sprite; Board and piece layers may
		-- belong to different ScreenGuis but share AbsolutePosition coordinates.
		local sourceScreen = uiBoard.getScreenGui(pieceObj) or gridInfo.screenGui
		pcall(function() gui.ScreenInsets = sourceScreen.ScreenInsets end)
		pcall(function() gui.SafeAreaCompatibility = sourceScreen.SafeAreaCompatibility end)
		pcall(function() gui.IgnoreGuiInset = sourceScreen.IgnoreGuiInset end)
		gui.Parent = pg
		uiBoard.arrowGui = gui
		local line = Instance.new("Frame")
		line.Name = "BestMoveLine"
		line.AnchorPoint = Vector2.new(0, 0.5)
		line.Position = UDim2.fromOffset(p1.X, p1.Y)
		line.Size = UDim2.fromOffset(math.max(0, length - 12), 5)
		line.Rotation = math.deg(math.atan2(delta.Y, delta.X))
		line.BackgroundColor3 = Color3.fromRGB(40, 235, 170)
		line.BackgroundTransparency = 0.12
		line.BorderSizePixel = 0
		line.ZIndex = 100
		line.Parent = gui
		Instance.new("UICorner", line).CornerRadius = UDim.new(1, 0)
		local head = Instance.new("TextLabel")
		head.Name = "BestMoveArrowHead"
		head.BackgroundTransparency = 1
		head.Size = UDim2.fromOffset(24, 24)
		head.AnchorPoint = Vector2.new(0.5, 0.5)
		head.Position = UDim2.fromOffset(p2.X - delta.Unit.X * 5, p2.Y - delta.Unit.Y * 5)
		head.Rotation = math.deg(math.atan2(delta.Y, delta.X))
		head.Text = "➤"
		head.TextColor3 = Color3.fromRGB(40, 235, 170)
		head.TextStrokeTransparency = 0.25
		head.TextSize = 24
		head.Font = Enum.Font.GothamBlack
		head.ZIndex = 101
		head.Parent = gui
		return true
	end)
	if not ok then diag("UI best-move arrow", result); return false end
	return result == true
end

local function findActiveChessTable(choice)
	local mode = env.__CABoardSource or "Physical"
	if mode == "ScreenUI" then return uiBoard.active(choice, false) end
	local list = listChessTables(false)
	if #list > 0 then
		if choice then
			for _, e in ipairs(list) do if e.id == choice or e.name == choice then return e.tbl, "manual", #list end end
		end
		return list[1].tbl, list[1].seated and "seated" or "nearest compatible board", #list
	end
	if mode == "Auto" then return uiBoard.active(choice, false) end
	return nil, nil, 0
end

function uiBoard.readBoardTiles(chessFolder, boardFolderOverride)
	local boardFolder = boardFolderOverride or findDirectAlias(chessFolder, BOARD_FOLDER_NAMES)
	if not boardFolder then return nil end
	local sources = {boardFolder}
	for _, child in ipairs(boardFolder:GetChildren()) do
		if isContainer(child) and BOARD_FOLDER_NAMES[normInstanceName(child.Name)] then
			sources[#sources + 1] = child
		end
	end
	local tiles, count = {}, 0
	for r = 1, 8 do
		tiles[r] = {}
		for c = 1, 8 do
			local tileObj
			for _, source in ipairs(sources) do
				local rFolder = source:FindFirstChild(tostring(r))
					or source:FindFirstChild("Row" .. tostring(r))
					or source:FindFirstChild("Rank" .. tostring(r))
				tileObj = rFolder and (rFolder:FindFirstChild(tostring(c))
					or rFolder:FindFirstChild("Tile" .. tostring(c))
					or rFolder:FindFirstChild("Square" .. tostring(c)))
				if not tileObj then
					tileObj = source:FindFirstChild(r .. "_" .. c) or source:FindFirstChild(r .. "." .. c)
				end
				local file = string.char(96 + c)
				if not tileObj then tileObj = source:FindFirstChild(file .. tostring(r)) end
				if not tileObj then
					tileObj = source:FindFirstChild("Square_" .. r .. "_" .. c)
						or source:FindFirstChild("Tile_" .. r .. "_" .. c)
						or source:FindFirstChild("Square" .. string.upper(file) .. tostring(r))
						or source:FindFirstChild("Tile" .. string.upper(file) .. tostring(r))
						or source:FindFirstChild("Square_" .. string.upper(file) .. tostring(r))
						or source:FindFirstChild("Tile_" .. string.upper(file) .. tostring(r))
				end
				if tileObj then break end
			end
			if tileObj then
				local pos = getPartPos(tileObj)
				if pos then
					tiles[r][c] = {obj = tileObj, pos = pos}
					count += 1
				end
			end
		end
	end
	if count < 56 then return nil end
	return tiles
end

local tileCache = {}
function uiBoard.getTiles(chessFolder, boardFolder)
	local cacheKey = boardFolder or chessFolder
	local cached = tileCache[cacheKey]
	if cached then
		local a, b = cached[1][1], cached[8][8]
		if a and b and a.obj and b.obj and a.obj.Parent and b.obj.Parent then return cached end
	end
	local t = uiBoard.readBoardTiles(chessFolder, boardFolder)
	tileCache[cacheKey] = t
	return t
end


----------------------------------------------------------------------
-- قواعد الشطرنج والتحقق من القانونية
----------------------------------------------------------------------
local KNIGHT_D = {{2,1},{2,-1},{-2,1},{-2,-1},{1,2},{1,-2},{-1,2},{-1,-2}}
local KING_D = {{1,0},{-1,0},{0,1},{0,-1},{1,1},{1,-1},{-1,1},{-1,-1}}

local function sqName(r, c) return FILES[c] .. tostring(r) end

local function isAttacked(board, r, c, by)
	local pr = (by == "White") and (r - 1) or (r + 1)
	if pr >= 1 and pr <= 8 then
		local row = board[pr]
		local p = c > 1 and row[c - 1]
		if p and p.color == by and p.type == "Pawn" then return true end
		p = c < 8 and row[c + 1]
		if p and p.color == by and p.type == "Pawn" then return true end
	end
	for i = 1, 8 do
		local d = KNIGHT_D[i]
		local nr, nc = r + d[1], c + d[2]
		if nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 then
			local p = board[nr][nc]
			if p and p.color == by and p.type == "Knight" then return true end
		end
	end
	for i = 1, 8 do
		local d = KING_D[i]
		local dr, dc = d[1], d[2]
		local nr, nc = r + dr, c + dc
		local first = true
		while nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 do
			local p = board[nr][nc]
			if p then
				if p.color == by then
					local t = p.type
					if t == "Queen" or (i <= 4 and t == "Rook") or (i > 4 and t == "Bishop") or (first and t == "King") then
						return true
					end
				end
				break
			end
			first = false
			nr += dr
			nc += dc
		end
	end
	return false
end

local function leastAttacker(board, r, c, color)
	local pr = (color == "White") and (r - 1) or (r + 1)
	if pr >= 1 and pr <= 8 then
		for dc = -1, 1, 2 do
			local cc = c + dc
			if cc >= 1 and cc <= 8 then
				local p = board[pr][cc]
				if p and p.color == color and p.type == "Pawn" then return pr, cc, PIECE_VALUE.Pawn end
			end
		end
	end
	local bestV, br, bc = math.huge, nil, nil
	for i = 1, 8 do
		local d = KNIGHT_D[i]
		local nr, nc = r + d[1], c + d[2]
		if nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 then
			local p = board[nr][nc]
			if p and p.color == color and p.type == "Knight" and PIECE_VALUE.Knight < bestV then
				bestV, br, bc = PIECE_VALUE.Knight, nr, nc
			end
		end
	end
	for i = 1, 8 do
		local d = KING_D[i]
		local dr, dc = d[1], d[2]
		local nr, nc = r + dr, c + dc
		local first = true
		while nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 do
			local p = board[nr][nc]
			if p then
				if p.color == color then
					local t = p.type
					if t == "Queen" or (i <= 4 and t == "Rook") or (i > 4 and t == "Bishop") or (first and t == "King") then
						local v = PIECE_VALUE[t]
						if v < bestV then bestV, br, bc = v, nr, nc end
					end
				end
				break
			end
			first = false
			nr += dr
			nc += dc
		end
	end
	return br, bc, (br and bestV or nil)
end

local function see(board, r, c, color)
	local ar, ac = leastAttacker(board, r, c, color)
	if not ar then return 0 end
	local target = board[r][c]
	local attacker = board[ar][ac]
	if not target then return 0 end
	board[r][c] = attacker
	board[ar][ac] = nil
	local gain = PIECE_VALUE[target.type] - see(board, r, c, OPP[color])
	board[ar][ac] = attacker
	board[r][c] = target
	return gain > 0 and gain or 0
end

-- Zobrist Hashing (رقمان 32-bit مستقلان لمنع التصادمات)
local bxor = (bit32 and bit32.bxor) or function(a, b)
	local r, p = 0, 1
	for _ = 1, 32 do
		local x, y = a % 2, b % 2
		if x ~= y then r = r + p end
		a = (a - x) / 2
		b = (b - y) / 2
		p = p * 2
	end
	return r
end

local ZB = {Z1 = {}, Z2 = {}, CR1 = {}, CR2 = {}, EP1 = {}, EP2 = {}, SIDE1 = {White = 0, Black = 0}, SIDE2 = {White = 0, Black = 0}}
do
	local state = 2463534242
	local function rnd()
		state = (state * 1664525 + 1013904223) % 4294967296
		return bxor(state, math.floor(state / 65536)) % 4294967296
	end
	for _, col in ipairs({"White", "Black"}) do
		ZB.Z1[col], ZB.Z2[col] = {}, {}
		for _, t in ipairs(PIECE_TYPES) do
			local a, b = {}, {}
			for sq = 1, 64 do a[sq] = rnd(); b[sq] = rnd() end
			ZB.Z1[col][t], ZB.Z2[col][t] = a, b
		end
	end
	for _, k in ipairs({"wK", "wQ", "bK", "bQ"}) do ZB.CR1[k] = rnd(); ZB.CR2[k] = rnd() end
	for c = 1, 8 do ZB.EP1[c] = rnd(); ZB.EP2[c] = rnd() end
	ZB.SIDE1.Black, ZB.SIDE2.Black = rnd(), rnd()
end

local function computeHash(board, st)
	local h1, h2 = 0, 0
	for r = 1, 8 do
		for c = 1, 8 do
			local p = board[r][c]
			if p then
				local sq = (r - 1) * 8 + c
				h1 = bxor(h1, ZB.Z1[p.color][p.type][sq])
				h2 = bxor(h2, ZB.Z2[p.color][p.type][sq])
			end
		end
	end
	for _, k in ipairs({"wK", "wQ", "bK", "bQ"}) do
		if st[k] then h1 = bxor(h1, ZB.CR1[k]); h2 = bxor(h2, ZB.CR2[k]) end
	end
	if st.ep then h1 = bxor(h1, ZB.EP1[st.ep.c]); h2 = bxor(h2, ZB.EP2[st.ep.c]) end
	return h1, h2
end

local function clearRights(st, r, c)
	if r == 1 then
		if c == 1 then st.wQ = false
		elseif c == 5 then st.wK = false; st.wQ = false
		elseif c == 8 then st.wK = false end
	elseif r == 8 then
		if c == 1 then st.bQ = false
		elseif c == 5 then st.bK = false; st.bQ = false
		elseif c == 8 then st.bK = false end
	end
end

local function makeMove(board, st, m)
	local piece = board[m.r1][m.c1]
	local color = piece.color
	local u = {
		cap = board[m.r2][m.c2], piece = piece,
		wK = st.wK, wQ = st.wQ, bK = st.bK, bQ = st.bQ, ep = st.ep,
		okr = st.kr[color], okc = st.kc[color], h1 = st.h1, h2 = st.h2,
	}
	local hashed = (st.h1 ~= nil and st.h2 ~= nil)
	local h1, h2 = st.h1, st.h2
	local from, to = (m.r1 - 1) * 8 + m.c1, (m.r2 - 1) * 8 + m.c2
	board[m.r1][m.c1] = nil
	if hashed then
		h1 = bxor(h1, ZB.Z1[color][piece.type][from]); h2 = bxor(h2, ZB.Z2[color][piece.type][from])
		if u.cap then
			h1 = bxor(h1, ZB.Z1[u.cap.color][u.cap.type][to]); h2 = bxor(h2, ZB.Z2[u.cap.color][u.cap.type][to])
		end
	end
	if m.isEP then
		u.epPawn = board[m.r1][m.c2]
		board[m.r1][m.c2] = nil
		if hashed and u.epPawn then
			local q = (m.r1 - 1) * 8 + m.c2
			h1 = bxor(h1, ZB.Z1[u.epPawn.color][u.epPawn.type][q]); h2 = bxor(h2, ZB.Z2[u.epPawn.color][u.epPawn.type][q])
		end
	end
	if piece.type == "King" then
		st.kr[color] = m.r2
		st.kc[color] = m.c2
	end
	local placed = piece
	if m.promo then
		placed = {type = m.promo, color = color, obj = piece.obj, name = piece.name}
	end
	board[m.r2][m.c2] = placed
	if hashed then
		h1 = bxor(h1, ZB.Z1[color][placed.type][to]); h2 = bxor(h2, ZB.Z2[color][placed.type][to])
	end
	if m.isCastle then
		local rf, rt
		if m.c2 == 7 then rf, rt = 8, 6 else rf, rt = 1, 4 end
		local rook = board[m.r1][rf]
		board[m.r1][rt] = rook
		board[m.r1][rf] = nil
		if hashed then
			local a, b = (m.r1 - 1) * 8 + rf, (m.r1 - 1) * 8 + rt
			h1 = bxor(bxor(h1, ZB.Z1[color].Rook[a]), ZB.Z1[color].Rook[b])
			h2 = bxor(bxor(h2, ZB.Z2[color].Rook[a]), ZB.Z2[color].Rook[b])
		end
	end
	clearRights(st, m.r1, m.c1)
	clearRights(st, m.r2, m.c2)
	if piece.type == "Pawn" and (m.r2 - m.r1 == 2 or m.r1 - m.r2 == 2) then
		st.ep = {r = (m.r1 + m.r2) // 2, c = m.c1}
	else
		st.ep = nil
	end
	if hashed then
		if u.wK ~= st.wK then h1 = bxor(h1, ZB.CR1.wK); h2 = bxor(h2, ZB.CR2.wK) end
		if u.wQ ~= st.wQ then h1 = bxor(h1, ZB.CR1.wQ); h2 = bxor(h2, ZB.CR2.wQ) end
		if u.bK ~= st.bK then h1 = bxor(h1, ZB.CR1.bK); h2 = bxor(h2, ZB.CR2.bK) end
		if u.bQ ~= st.bQ then h1 = bxor(h1, ZB.CR1.bQ); h2 = bxor(h2, ZB.CR2.bQ) end
		if u.ep then h1 = bxor(h1, ZB.EP1[u.ep.c]); h2 = bxor(h2, ZB.EP2[u.ep.c]) end
		if st.ep then h1 = bxor(h1, ZB.EP1[st.ep.c]); h2 = bxor(h2, ZB.EP2[st.ep.c]) end
		st.h1, st.h2 = h1, h2
	end
	return u
end

local function unmakeMove(board, st, m, u)
	local piece = u.piece
	board[m.r1][m.c1] = piece
	board[m.r2][m.c2] = u.cap
	if m.isEP then board[m.r1][m.c2] = u.epPawn end
	if m.isCastle then
		if m.c2 == 7 then
			board[m.r1][8] = board[m.r1][6]; board[m.r1][6] = nil
		else
			board[m.r1][1] = board[m.r1][4]; board[m.r1][4] = nil
		end
	end
	st.wK, st.wQ, st.bK, st.bQ = u.wK, u.wQ, u.bK, u.bQ
	st.ep = u.ep
	st.kr[piece.color] = u.okr
	st.kc[piece.color] = u.okc
	st.h1, st.h2 = u.h1, u.h2
end

local PROMO_ORDER = {"Queen", "Knight", "Rook", "Bishop"}
local PROMO_SCORE = {9000, 5000, 4000, 3000}
local PROMO_LETTER = {Queen = "q", Rook = "r", Bishop = "b", Knight = "n"}

local function genMoves(board, st, color, capsOnly)
	local moves, n = {}, 0
	local enemy = OPP[color]
	local dir = (color == "White") and 1 or -1
	local startRow = (color == "White") and 2 or 7
	local promoRow = (color == "White") and 8 or 1
	local home = (color == "White") and 1 or 8

	for r = 1, 8 do
		for c = 1, 8 do
			local p = board[r][c]
			if p and p.color == color then
				local t = p.type
				if t == "Pawn" then
					local nr = r + dir
					if nr >= 1 and nr <= 8 then
						if not board[nr][c] then
							if nr == promoRow then
								for pi = 1, (capsOnly and 1 or 4) do
									n += 1; moves[n] = {r1 = r, c1 = c, r2 = nr, c2 = c, promo = PROMO_ORDER[pi], score = PROMO_SCORE[pi]}
								end
							elseif not capsOnly then
								n += 1; moves[n] = {r1 = r, c1 = c, r2 = nr, c2 = c, score = 0}
								if r == startRow and not board[nr + dir][c] then
									n += 1; moves[n] = {r1 = r, c1 = c, r2 = nr + dir, c2 = c, score = 0}
								end
							end
						end
						for dc = -1, 1, 2 do
							local nc = c + dc
							if nc >= 1 and nc <= 8 then
								local tp = board[nr][nc]
								if tp and tp.color == enemy then
									local cs = PIECE_VALUE[tp.type] * 16 - 100
									if nr == promoRow then
										for pi = 1, (capsOnly and 1 or 4) do
											n += 1; moves[n] = {r1 = r, c1 = c, r2 = nr, c2 = nc, promo = PROMO_ORDER[pi], score = cs + PROMO_SCORE[pi]}
										end
									else
										n += 1; moves[n] = {r1 = r, c1 = c, r2 = nr, c2 = nc, score = cs}
									end
								elseif not tp and st.ep and st.ep.r == nr and st.ep.c == nc then
									local vp = board[r][nc]
									if vp and vp.type == "Pawn" and vp.color == enemy then
										n += 1
										moves[n] = {r1 = r, c1 = c, r2 = nr, c2 = nc, isEP = true, score = 1500}
									end
								end
							end
						end
					end
				elseif t == "Knight" or t == "King" then
					local deltas = (t == "Knight") and KNIGHT_D or KING_D
					for i = 1, 8 do
						local nr, nc = r + deltas[i][1], c + deltas[i][2]
						if nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 then
							local tp = board[nr][nc]
							if not tp then
								if not capsOnly then
									n += 1; moves[n] = {r1 = r, c1 = c, r2 = nr, c2 = nc, score = 0}
								end
							elseif tp.color == enemy then
								n += 1
								moves[n] = {r1 = r, c1 = c, r2 = nr, c2 = nc, score = PIECE_VALUE[tp.type] * 16 - PIECE_VALUE[t]}
							end
						end
					end
					if t == "King" and not capsOnly and r == home and c == 5 then
						local kRight = (color == "White") and st.wK or st.bK
						local qRight = (color == "White") and st.wQ or st.bQ
						if (kRight or qRight) and not isAttacked(board, home, 5, enemy) then
							if kRight then
								local rk = board[home][8]
								if rk and rk.type == "Rook" and rk.color == color and not board[home][6] and not board[home][7]
									and not isAttacked(board, home, 6, enemy) and not isAttacked(board, home, 7, enemy) then
									n += 1; moves[n] = {r1 = home, c1 = 5, r2 = home, c2 = 7, isCastle = true, score = 50}
								end
							end
							if qRight then
								local rq = board[home][1]
								if rq and rq.type == "Rook" and rq.color == color
									and not board[home][2] and not board[home][3] and not board[home][4]
									and not isAttacked(board, home, 4, enemy) and not isAttacked(board, home, 3, enemy) then
									n += 1; moves[n] = {r1 = home, c1 = 5, r2 = home, c2 = 3, isCastle = true, score = 50}
								end
							end
						end
					end
				else
					local from, to = 1, 8
					if t == "Rook" then to = 4 elseif t == "Bishop" then from = 5 end
					for i = from, to do
						local dr, dc = KING_D[i][1], KING_D[i][2]
						local nr, nc = r + dr, c + dc
						while nr >= 1 and nr <= 8 and nc >= 1 and nc <= 8 do
							local tp = board[nr][nc]
							if not tp then
								if not capsOnly then
									n += 1; moves[n] = {r1 = r, c1 = c, r2 = nr, c2 = nc, score = 0}
								end
							else
								if tp.color == enemy then
									n += 1
									moves[n] = {r1 = r, c1 = c, r2 = nr, c2 = nc, score = PIECE_VALUE[tp.type] * 16 - PIECE_VALUE[t]}
								end
								break
							end
							nr += dr
							nc += dc
						end
					end
				end
			end
		end
	end
	return moves
end

local function legalMoves(board, st, color)
	local enemy = OPP[color]
	local legal = {}
	for _, m in ipairs(genMoves(board, st, color, false)) do
		local u = makeMove(board, st, m)
		if not isAttacked(board, st.kr[color], st.kc[color], enemy) then
			legal[#legal + 1] = m
		end
		unmakeMove(board, st, m, u)
	end
	return legal
end

local function findLegal(board, st, color, mv)
	if not mv then return nil end
	for _, m in ipairs(legalMoves(board, st, color)) do
		if m.r1 == mv.r1 and m.c1 == mv.c1 and m.r2 == mv.r2 and m.c2 == mv.c2
			and (m.promo and PROMO_LETTER[m.promo] or nil) == mv.promoChar then
			return m
		end
	end
	return nil
end

local PST = {}
PST.PAWN = {
	{0,  0,  0,  0,  0,  0,  0,  0},
	{5, 10, 10,-20,-20, 10, 10,  5},
	{5, -5,-10,  0,  0,-10, -5,  5},
	{0,  0,  0, 22, 22,  0,  0,  0},
	{5,  5, 10, 27, 27, 10,  5,  5},
	{10,10, 20, 32, 32, 20, 10, 10},
	{50,50, 50, 50, 50, 50, 50, 50},
	{0,  0,  0,  0,  0,  0,  0,  0}
}
PST.KNIGHT = {
	{-50,-40,-30,-30,-30,-30,-40,-50},
	{-40,-20,  0,  5,  5,  0,-20,-40},
	{-30,  5, 10, 15, 15, 10,  5,-30},
	{-30,  0, 15, 22, 22, 15,  0,-30},
	{-30,  5, 15, 22, 22, 15,  5,-30},
	{-30,  0, 10, 15, 15, 10,  0,-30},
	{-40,-20,  0,  0,  0,  0,-20,-40},
	{-50,-40,-30,-30,-30,-30,-40,-50}
}
PST.BISHOP = {
	{-20,-10,-10,-10,-10,-10,-10,-20},
	{-10,  5,  0,  0,  0,  0,  5,-10},
	{-10, 10, 10, 10, 10, 10, 10,-10},
	{-10,  0, 10, 12, 12, 10,  0,-10},
	{-10,  5,  5, 12, 12,  5,  5,-10},
	{-10,  0,  5, 10, 10,  5,  0,-10},
	{-10,  0,  0,  0,  0,  0,  0,-10},
	{-20,-10,-10,-10,-10,-10,-10,-20}
}
PST.KING_MID = {
	{20, 30, 10,  0,  0, 10, 30, 20},
	{20, 20,  0,  0,  0,  0, 20, 20},
	{-10,-20,-20,-20,-20,-20,-20,-10},
	{-20,-30,-30,-40,-40,-30,-30,-20},
	{-30,-40,-40,-50,-50,-40,-40,-30},
	{-30,-40,-40,-50,-50,-40,-40,-30},
	{-30,-40,-40,-50,-50,-40,-40,-30},
	{-30,-40,-40,-50,-50,-40,-40,-30}
}

-- ===== المحرك المحلي (احتياطي فقط، ويُعرض دائماً كـ "Local Engine") =====
local INF = 1e9
local PASSED_BONUS = {0, 0, 10, 20, 35, 60, 100, 0}
local EV = {wPawnFile = {0, 0, 0, 0, 0, 0, 0, 0}, bPawnFile = {0, 0, 0, 0, 0, 0, 0, 0}, wpR = {}, wpC = {}, bpR = {}, bpC = {}, rkR = {}, rkC = {}, rkW = {}}

local function evaluateWhite(board)
	local score = 0
	local wMat, bMat = 0, 0
	local wk, wkc, bk, bkc
	local wBish, bBish, minors, heavy = 0, 0, 0, 0
	local nwp, nbp, nrk = 0, 0, 0
	for c = 1, 8 do EV.wPawnFile[c] = 0; EV.bPawnFile[c] = 0 end
	for r = 1, 8 do
		local row = board[r]
		for c = 1, 8 do
			local p = row[c]
			if p then
				local t = p.type
				local isW = (p.color == "White")
				if t == "King" then
					if isW then wk, wkc = r, c else bk, bkc = r, c end
				else
					local v = PIECE_VALUE[t]
					local pr = isW and r or (9 - r)
					local bonus = 0
					if t == "Pawn" then
						bonus = PST.PAWN[pr][c]
						if isW then
							nwp += 1; EV.wpR[nwp] = r; EV.wpC[nwp] = c; EV.wPawnFile[c] += 1
						else
							nbp += 1; EV.bpR[nbp] = r; EV.bpC[nbp] = c; EV.bPawnFile[c] += 1
						end
					elseif t == "Knight" then
						bonus = PST.KNIGHT[pr][c]; minors += 1
					elseif t == "Bishop" then
						bonus = PST.BISHOP[pr][c]; minors += 1
						if isW then wBish += 1 else bBish += 1 end
					elseif t == "Rook" then
						bonus = (pr == 7) and 22 or 0; heavy += 1
						nrk += 1; EV.rkR[nrk] = r; EV.rkC[nrk] = c; EV.rkW[nrk] = isW
					else
						bonus = (4 - math.abs(r - 4.5)) * 2 + (4 - math.abs(c - 4.5)) * 2; heavy += 1
					end
					if t ~= "Pawn" then
						if isW then wMat += v else bMat += v end
					end
					if isW then score += v + bonus else score -= v + bonus end
				end
			end
		end
	end
	if nwp + nbp == 0 and heavy == 0 and minors <= 1 then return 0 end
	if wBish >= 2 then score += 30 end
	if bBish >= 2 then score -= 30 end
	for c = 1, 8 do
		if EV.wPawnFile[c] > 1 then score -= 12 * (EV.wPawnFile[c] - 1) end
		if EV.bPawnFile[c] > 1 then score += 12 * (EV.bPawnFile[c] - 1) end
	end
	for i = 1, nwp do
		local r, c = EV.wpR[i], EV.wpC[i]
		local passed = true
		for j = 1, nbp do
			if EV.bpR[j] > r and math.abs(EV.bpC[j] - c) <= 1 then passed = false; break end
		end
		if passed then score += PASSED_BONUS[r] end
	end
	for i = 1, nbp do
		local r, c = EV.bpR[i], EV.bpC[i]
		local passed = true
		for j = 1, nwp do
			if EV.wpR[j] < r and math.abs(EV.wpC[j] - c) <= 1 then passed = false; break end
		end
		if passed then score -= PASSED_BONUS[9 - r] end
	end
	for i = 1, nrk do
		local c = EV.rkC[i]
		if EV.rkW[i] then
			if EV.wPawnFile[c] == 0 then score += (EV.bPawnFile[c] == 0) and 25 or 12 end
		elseif EV.bPawnFile[c] == 0 then
			score -= (EV.wPawnFile[c] == 0) and 25 or 12
		end
	end
	local endgame = (wMat + bMat) <= 2600
	if wk then
		if endgame then
			score += (7 - (math.abs(wk - 4.5) + math.abs(wkc - 4.5))) * 8
		else
			score += PST.KING_MID[wk][wkc]
			if wk <= 2 then
				for dc = -1, 1 do
					local cc = wkc + dc
					if cc >= 1 and cc <= 8 then
						local sp = board[wk + 1][cc]
						if sp and sp.type == "Pawn" and sp.color == "White" then score += 10 end
					end
				end
			end
		end
	end
	if bk then
		if endgame then
			score -= (7 - (math.abs(bk - 4.5) + math.abs(bkc - 4.5))) * 8
		else
			score -= PST.KING_MID[9 - bk][bkc]
			if bk >= 7 then
				for dc = -1, 1 do
					local cc = bkc + dc
					if cc >= 1 and cc <= 8 then
						local sp = board[bk - 1][cc]
						if sp and sp.type == "Pawn" and sp.color == "Black" then score -= 10 end
					end
				end
			end
		end
	end
	return score
end

local function evaluate(board, color)
	local sc = evaluateWhite(board)
	return (color == "White") and sc or -sc
end

local PROMO_PACK = {Queen = 1, Rook = 2, Bishop = 3, Knight = 4}
local function packMove(m)
	local base = (((m.r1 - 1) * 8 + (m.c1 - 1)) * 64) + (m.r2 - 1) * 8 + (m.c2 - 1) + 1
	local p = m.promo and PROMO_PACK[m.promo] or 0
	return base * 8 + p
end

-- جدول تحويل مُدار ومُعاد استخدامه خلال الجلسة مع تتبع الجيل (ttg) لتجنب الإدخالات القديمة
local sharedTT = {gen = 0, tt1 = {}, tt2 = {}, ttd = {}, tts = {}, ttf = {}, ttm = {}, ttg = {}}
local function resetTTIfNeeded(forceClear)
	sharedTT.gen += 1
	if forceClear or sharedTT.gen > 64 then
		sharedTT.gen = 1
		sharedTT.tt1 = {}
		sharedTT.tt2 = {}
		sharedTT.ttd = {}
		sharedTT.tts = {}
		sharedTT.ttf = {}
		sharedTT.ttm = {}
		sharedTT.ttg = {}
	end
end

local searchState = {
	nodes = 0, deadline = 0, aborted = false, lastYield = 0,
	killers1 = {}, killers2 = {}, history = {White = {}, Black = {}},
	pathH1 = {}, pathH2 = {},
}

local function checkTime()
	local S = searchState
	S.nodes += 1
	if S.nodes % 512 == 0 then
		local now = tick()
		if now > S.deadline then S.aborted = true end
		if S.cancel and S.cancel() then S.aborted = true end
		if now - S.lastYield > 0.012 then
			task.wait()
			S.lastYield = tick()
		end
	end
end

local function sortMoves(moves)
	table.sort(moves, function(a, b) return a.score > b.score end)
end

local function isRepetition(k1, k2, ply)
	local S = searchState
	for p = ply - 2, 0, -2 do
		if S.pathH1[p] == k1 and S.pathH2[p] == k2 then
			return true
		end
	end
	return false
end

local function quiesce(board, st, color, alpha, beta, qd)
	checkTime()
	if searchState.aborted then return 0 end
	local enemy = OPP[color]
	local inCheck = isAttacked(board, st.kr[color], st.kc[color], enemy)
	if not inCheck then
		local stand = evaluate(board, color)
		if qd <= 0 or stand >= beta then return stand end
		if stand > alpha then alpha = stand end
	elseif qd <= -8 then
		return evaluate(board, color)
	end
	local moves = genMoves(board, st, color, not inCheck)
	sortMoves(moves)
	local legalCount = 0
	for i = 1, #moves do
		local m = moves[i]
		local u = makeMove(board, st, m)
		if not isAttacked(board, st.kr[color], st.kc[color], enemy) then
			legalCount += 1
			local score = -quiesce(board, st, enemy, -beta, -alpha, qd - 1)
			unmakeMove(board, st, m, u)
			if searchState.aborted then return 0 end
			if score >= beta then return score end
			if score > alpha then alpha = score end
		else
			unmakeMove(board, st, m, u)
		end
	end
	if inCheck and legalCount == 0 then return -MATE + (6 - qd) end
	return alpha
end

-- flags: 0 دقيق (Exact)، 1 حد أدنى (Beta cutoff)، 2 حد أعلى (Alpha fail)
local function negamax(board, st, color, depth, alpha, beta, ply, useTT)
	checkTime()
	local S = searchState
	if S.aborted then return 0 end

	local k1 = bxor(st.h1, ZB.SIDE1[color])
	local k2 = bxor(st.h2, ZB.SIDE2[color])
	if ply > 0 and isRepetition(k1, k2, ply) then
		return 0
	end
	S.pathH1[ply] = k1
	S.pathH2[ply] = k2

	local enemy = OPP[color]
	local inCheck = isAttacked(board, st.kr[color], st.kc[color], enemy)
	if inCheck and ply < 16 then depth += 1 end
	if depth <= 0 then return quiesce(board, st, color, alpha, beta, 6) end

	local alphaOrig = alpha
	local idx, ttMove
	local curGen = sharedTT.gen
	if useTT then
		idx = (k1 % TT_SIZE) + 1
		if sharedTT.ttg[idx] == curGen and sharedTT.tt1[idx] == k1 and sharedTT.tt2[idx] == k2 then
			ttMove = sharedTT.ttm[idx]
			if sharedTT.ttd[idx] >= depth then
				local sc, fl = sharedTT.tts[idx], sharedTT.ttf[idx]
				if fl == 0 or (fl == 1 and sc >= beta) or (fl == 2 and sc <= alpha) then
					return sc
				end
			end
		end
	end

	local moves = genMoves(board, st, color, false)
	local kMove1 = (ply <= MAX_PLY) and S.killers1[ply] or nil
	local kMove2 = (ply <= MAX_PLY) and S.killers2[ply] or nil
	local histTbl = S.history[color]

	for i = 1, #moves do
		local m = moves[i]
		local pm = packMove(m)
		if ttMove and pm == ttMove then
			m.score += 1000000
		elseif m.score == 0 then
			if kMove1 and pm == kMove1 then
				m.score += 900
			elseif kMove2 and pm == kMove2 then
				m.score += 800
			else
				local h = histTbl[pm]
				if h then m.score += math.min(700, h) end
			end
		end
	end
	sortMoves(moves)

	local legalCount, best, bestMove = 0, -INF, nil
	for i = 1, #moves do
		local m = moves[i]
		local isQuiet = (board[m.r2][m.c2] == nil and not m.isEP and not m.promo)
		local u = makeMove(board, st, m)
		if not isAttacked(board, st.kr[color], st.kc[color], enemy) then
			legalCount += 1
			local score = -negamax(board, st, enemy, depth - 1, -beta, -alpha, ply + 1, useTT)
			unmakeMove(board, st, m, u)
			if S.aborted then return 0 end
			if score > best then best = score; bestMove = m end
			if score > alpha then alpha = score end
			if alpha >= beta then
				if isQuiet and ply <= MAX_PLY then
					local pm = packMove(m)
					if S.killers1[ply] ~= pm then
						S.killers2[ply] = S.killers1[ply]
						S.killers1[ply] = pm
					end
					histTbl[pm] = (histTbl[pm] or 0) + depth * depth
				end
				break
			end
		else
			unmakeMove(board, st, m, u)
		end
	end

	if legalCount == 0 then
		if inCheck then return -(MATE - ply) end
		return 0
	end

	if useTT and math.abs(best) < MATE - 200 then
		if sharedTT.ttg[idx] ~= curGen or sharedTT.tt1[idx] ~= k1 or sharedTT.tt2[idx] ~= k2 or (sharedTT.ttd[idx] or 0) <= depth then
			local fl = 0
			if best <= alphaOrig then fl = 2 elseif best >= beta then fl = 1 end
			sharedTT.ttg[idx] = curGen
			sharedTT.tt1[idx] = k1
			sharedTT.tt2[idx] = k2
			sharedTT.ttd[idx] = depth
			sharedTT.tts[idx] = best
			sharedTT.ttf[idx] = fl
			sharedTT.ttm[idx] = bestMove and packMove(bestMove) or nil
		end
	end
	return best
end

local function copyBoard(board)
	local nb = {}
	for r = 1, 8 do
		nb[r] = {}
		for c = 1, 8 do
			local p = board[r][c]
			if p then nb[r][c] = {type = p.type, color = p.color, obj = p.obj, name = p.name} end
		end
	end
	return nb
end

local function copyState(st)
	return {
		wK = st.wK, wQ = st.wQ, bK = st.bK, bQ = st.bQ,
		kr = {White = st.kr.White, Black = st.kr.Black},
		kc = {White = st.kc.White, Black = st.kc.Black},
		ep = st.ep,
	}
end

local function moveToUci(m)
	local t = sqName(m.r1, m.c1) .. sqName(m.r2, m.c2)
	if m.promo then t = t .. PROMO_LETTER[m.promo] end
	return t
end

local function initSearchState(timeLimit, cancelFn)
	local t0 = tick()
	searchState = {
		nodes = 0,
		deadline = t0 + timeLimit,
		aborted = false,
		lastYield = t0,
		cancel = cancelFn,
		killers1 = {},
		killers2 = {},
		history = {White = {}, Black = {}},
		pathH1 = {},
		pathH2 = {},
	}
	return t0
end

local function searchBest(board, st, color, timeLimit, maxDepth, useTT, cancelFn)
	if useTT == nil then useTT = true end
	local root = legalMoves(board, st, color)
	if #root == 0 then return nil, 0, 0, 0 end
	resetTTIfNeeded(false)
	local prevH1, prevH2 = st.h1, st.h2
	st.h1, st.h2 = computeHash(board, st)
	sortMoves(root)
	local enemy = OPP[color]
	local t0 = initSearchState(timeLimit, cancelFn)
	local bestMove, bestScore, doneDepth = root[1], 0, 0
	local rootScores = {}
	local rootK1 = bxor(st.h1, ZB.SIDE1[color])
	local rootK2 = bxor(st.h2, ZB.SIDE2[color])

	for depth = 1, maxDepth do
		local iterBest, iterScore, alpha = nil, -INF, -INF
		local iterScores = {}
		searchState.pathH1[0] = rootK1
		searchState.pathH2[0] = rootK2
		for _, m in ipairs(root) do
			if cancelFn and cancelFn() then searchState.aborted = true; break end
			local u = makeMove(board, st, m)
			local score = -negamax(board, st, enemy, depth - 1, -INF, -alpha, 1, useTT)
			unmakeMove(board, st, m, u)
			if searchState.aborted then break end
			iterScores[m] = score
			if score > iterScore then iterScore = score; iterBest = m end
			if score > alpha then alpha = score end
		end
		if searchState.aborted or not iterBest then break end
		bestMove, bestScore, doneDepth = iterBest, iterScore, depth
		rootScores = iterScores
		for i, m in ipairs(root) do
			if m == iterBest then
				table.remove(root, i)
				table.insert(root, 1, m)
				break
			end
		end
		if math.abs(bestScore) > MATE - 100 then break end
	end
	st.h1, st.h2 = prevH1, prevH2
	return bestMove, bestScore, doneDepth, searchState.nodes, rootScores, root
end

local function extractPV(board, st, color, firstMove, maxLen)
	local pv = {moveToUci(firstMove)}
	local b, s2 = copyBoard(board), copyState(st)
	s2.h1, s2.h2 = computeHash(b, s2)
	makeMove(b, s2, firstMove)
	local side = OPP[color]
	local seen = {}
	local curGen = sharedTT.gen
	for _ = 2, maxLen do
		local k1 = bxor(s2.h1, ZB.SIDE1[side])
		local k2 = bxor(s2.h2, ZB.SIDE2[side])
		local repKey = tostring(k1) .. ":" .. tostring(k2)
		if seen[repKey] then break end
		seen[repKey] = true
		local idx = (k1 % TT_SIZE) + 1
		if sharedTT.ttg[idx] ~= curGen or sharedTT.tt1[idx] ~= k1 or sharedTT.tt2[idx] ~= k2 or not sharedTT.ttm[idx] then break end
		local found
		for _, m in ipairs(legalMoves(b, s2, side)) do
			if packMove(m) == sharedTT.ttm[idx] then found = m; break end
		end
		if not found then break end
		pv[#pv + 1] = moveToUci(found)
		makeMove(b, s2, found)
		side = OPP[side]
	end
	return pv
end

local function localAlternatives(board, st, color, best, rootScores, depth, timeBudget, cancelFn, want)
	local cands = {}
	for m, sc in pairs(rootScores) do
		if m ~= best then cands[#cands + 1] = {m = m, sc = sc} end
	end
	table.sort(cands, function(a, b) return a.sc > b.sc end)
	local out = {}
	local enemy = OPP[color]
	local prevH1, prevH2 = st.h1, st.h2
	st.h1, st.h2 = computeHash(board, st)
	local t0 = initSearchState(timeBudget, cancelFn)
	local rootK1 = bxor(st.h1, ZB.SIDE1[color])
	local rootK2 = bxor(st.h2, ZB.SIDE2[color])

	for i = 1, math.min(want, #cands) do
		if tick() - t0 > timeBudget or searchState.aborted then break end
		searchState.pathH1[0] = rootK1
		searchState.pathH2[0] = rootK2
		local m = cands[i].m
		local u = makeMove(board, st, m)
		local score = -negamax(board, st, enemy, depth - 1, -INF, INF, 1, true)
		unmakeMove(board, st, m, u)
		if searchState.aborted then break end
		out[#out + 1] = {m = m, score = score}
	end
	st.h1, st.h2 = prevH1, prevH2
	table.sort(out, function(a, b) return a.score > b.score end)
	return out
end

local function boardToFEN(board, turnColor, st, halfmoveClock, fullmoveNumber)
	local rows = {}
	for r = 8, 1, -1 do
		local empty, rowStr = 0, ""
		for c = 1, 8 do
			local p = board[r][c]
			if not p then
				empty += 1
			else
				if empty > 0 then rowStr ..= tostring(empty); empty = 0 end
				local ch = PIECE_CHAR[p.type]
				rowStr ..= (p.color == "White") and ch or string.lower(ch)
			end
		end
		if empty > 0 then rowStr ..= tostring(empty) end
		rows[#rows + 1] = rowStr
	end
	local castle = (st.wK and "K" or "") .. (st.wQ and "Q" or "") .. (st.bK and "k" or "") .. (st.bQ and "q" or "")
	if castle == "" then castle = "-" end
	local ep = st.ep and sqName(st.ep.r, st.ep.c) or "-"
	local boardPart = table.concat(rows, "/") .. " " .. ((turnColor == "White") and "w" or "b")
	halfmoveClock = math.max(0, math.floor(tonumber(halfmoveClock) or 0))
	fullmoveNumber = math.max(1, math.floor(tonumber(fullmoveNumber) or 1))
	return boardPart .. " " .. castle .. " " .. ep .. " " .. tostring(halfmoveClock) .. " " .. tostring(fullmoveNumber), boardPart
end

local function uciToMove(uci)
	if type(uci) ~= "string" or #uci < 4 then return nil end
	local c1 = FILE_TO_COL[string.sub(uci, 1, 1)]
	local r1 = tonumber(string.sub(uci, 2, 2))
	local c2 = FILE_TO_COL[string.sub(uci, 3, 3)]
	local r2 = tonumber(string.sub(uci, 4, 4))
	local promoChar = (#uci >= 5) and string.sub(uci, 5, 5) or nil
	if promoChar and not string.find("qrbn", promoChar, 1, true) then return nil end
	if c1 and r1 and c2 and r2 and r1 >= 1 and r1 <= 8 and r2 >= 1 and r2 <= 8 then
		return {r1 = r1, c1 = c1, r2 = r2, c2 = c2, promoChar = promoChar}
	end
	return nil
end

local function scanThreats(board, color)
	local enemy = OPP[color]
	local list = {}
	for r = 1, 8 do
		for c = 1, 8 do
			local p = board[r][c]
			if p and p.color == color and p.type ~= "King" then
				if see(board, r, c, enemy) > 0 then
					list[#list + 1] = p.name .. "@" .. sqName(r, c)
				end
			end
		end
	end
	return list
end

----------------------------------------------------------------------
-- مسح الرقعة وتتبع التاريخ الموثوق لـ Castling و En Passant
----------------------------------------------------------------------
local BACK_RANK = {"Rook", "Knight", "Bishop", "Queen", "King", "Bishop", "Knight", "Rook"}
local function isStartPosition(board)
	for c = 1, 8 do
		local a, b, x, y = board[1][c], board[2][c], board[7][c], board[8][c]
		if not (a and a.color == "White" and a.type == BACK_RANK[c]) then return false end
		if not (b and b.color == "White" and b.type == "Pawn") then return false end
		if not (x and x.color == "Black" and x.type == "Pawn") then return false end
		if not (y and y.color == "Black" and y.type == BACK_RANK[c]) then return false end
	end
	return true
end

function uiBoard.buildLogical(raw, fr, fc)
	local lb = {}
	for r = 1, 8 do lb[r] = {} end
	for r = 1, 8 do
		for c = 1, 8 do
			local p = raw[r][c]
			if p then lb[fr and (9 - r) or r][fc and (9 - c) or c] = p end
		end
	end
	return lb
end

function uiBoard.nearestTileDist(tiles, pPos)
	local bestR, bestC, bestD = nil, nil, math.huge
	for r = 1, 8 do
		for c = 1, 8 do
			local t = tiles[r][c]
			if t then
				local dx, dz = pPos.X - t.pos.X, pPos.Z - t.pos.Z
				local d = math.sqrt(dx * dx + dz * dz)
				if d < bestD then bestD, bestR, bestC = d, r, c end
			end
		end
	end
	return bestR, bestC, bestD
end

function uiBoard.computeTileSpacing(tiles)
	local sum, n = 0, 0
	for r = 1, 8 do
		for c = 1, 8 do
			local a = tiles[r][c]
			if a then
				if c < 8 and tiles[r][c + 1] then
					sum += (tiles[r][c + 1].pos - a.pos).Magnitude
					n += 1
				end
				if r < 8 and tiles[r + 1][c] then
					sum += (tiles[r + 1][c].pos - a.pos).Magnitude
					n += 1
				end
			end
		end
	end
	return (n > 0) and (sum / n) or 1.2
end

----------------------------------------------------------------------
-- محول فيزيائي احتياطي للطاولات التي لا تستخدم مجلدات White/Black/Board.
-- لا يُفعّل إلا عند ربط اللاعب بمقعد داخل جذر ChessTableset/Chess.
----------------------------------------------------------------------
function uiBoard.parseCoordinateTileName(name)
	local n = normInstanceName(name)
	n = n:gsub("^square", ""):gsub("^tile", ""):gsub("^cell", "")
	local file, rank = n:match("^([a-h])([1-8])$")
	if file and rank then return tonumber(rank), FILE_TO_COL[file] end
	local r, c = n:match("^([1-8])([1-8])$")
	if r and c then return tonumber(r), tonumber(c) end
	return nil
end

function uiBoard.buildNamedPhysicalTiles(root)
	if not root then return nil end
	local grid, count = {}, 0
	for r = 1, 8 do grid[r] = {} end
	local ok, descendants = pcall(function() return root:GetDescendants() end)
	if not ok then return nil end
	for _, inst in ipairs(descendants) do
		if inst:IsA("BasePart") then
			local r, c = uiBoard.parseCoordinateTileName(inst.Name)
			if r and c and not grid[r][c] then
				grid[r][c] = {obj = inst, pos = inst.Position}
				count += 1
			end
		end
	end
	if count < 56 then return nil end
	for r = 1, 8 do for c = 1, 8 do if not grid[r][c] then return nil end end end
	return grid
end

function uiBoard.partLooksLikeBoardSurface(part)
	if not part or not part:IsA("BasePart") then return false end
	local x, z, y = part.Size.X, part.Size.Z, part.Size.Y
	-- بعض تجارب Roblox تصغّر رقعة 8x8 إلى 4-7 studs؛ الحجم وحده لا يستبعدها.
	if x < 4 or z < 4 or y > math.min(x, z) * 0.45 then return false end
	local ratio = x / math.max(z, 0.001)
	if ratio < 0.72 or ratio > 1.38 then return false end
	local n = normInstanceName(part.Name)
	if string.find(n, "seat", 1, true) or string.find(n, "chair", 1, true) then return false end
	return true
end

function uiBoard.getBoardSurface(root, seatPosition)
	if not root then return nil end
	local candidates = {}
	if root:IsA("BasePart") and uiBoard.partLooksLikeBoardSurface(root) then
		candidates[#candidates + 1] = root
	end
	local ok, descendants = pcall(function() return root:GetDescendants() end)
	if ok then
		for _, inst in ipairs(descendants) do
			if inst:IsA("BasePart") and uiBoard.partLooksLikeBoardSurface(inst) then
				candidates[#candidates + 1] = inst
			end
		end
	end
	local best, bestScore = nil, -math.huge
	for _, part in ipairs(candidates) do
		local n = normInstanceName(part.Name)
		local nameScore = (string.find(n, "chessboard", 1, true) and 100)
			or (string.find(n, "board", 1, true) and 70)
			or (string.find(n, "surface", 1, true) and 30) or 0
		local areaScore = math.min(part.Size.X, part.Size.Z)
		local dist = seatPosition and (part.Position - seatPosition).Magnitude or 0
		if not seatPosition or dist <= 55 then
			local score = nameScore + math.min(areaScore, 40) * 0.35 - dist * 3.0
			if score > bestScore then best, bestScore = part, score end
		end
	end
	return best
end

function uiBoard.buildSyntheticTiles(surface)
	if not surface or not uiBoard.partLooksLikeBoardSurface(surface) then return nil end
	local grid = {}
	for r = 1, 8 do
		grid[r] = {}
		for c = 1, 8 do
			local x = -surface.Size.X * 0.5 + ((c - 0.5) * surface.Size.X / 8)
			local z = -surface.Size.Z * 0.5 + ((r - 0.5) * surface.Size.Z / 8)
			local pos = surface.CFrame:PointToWorldSpace(Vector3.new(x, surface.Size.Y * 0.5 + 0.03, z))
			grid[r][c] = {obj = surface, pos = pos}
		end
	end
	return grid
end

function uiBoard.findBoardContainer(root)
	if not root then return nil end
	local rn = normInstanceName(root.Name)
	if string.find(rn, "chessboard", 1, true) or rn == "board" or string.find(rn, "boardmodel", 1, true) then return root end
	local ok, descendants = pcall(function() return root:GetDescendants() end)
	if not ok then return root end
	local best, bestScore = nil, -math.huge
	for _, inst in ipairs(descendants) do
		if isContainer(inst) then
			local n = normInstanceName(inst.Name)
			local score = (string.find(n, "chessboard", 1, true) and 100) or (string.find(n, "board", 1, true) and 70) or 0
			if score > bestScore then best, bestScore = inst, score end
		end
	end
	return best
end

function uiBoard.buildGeometryPhysicalTiles(root, seatPosition)
	if not root then return nil end
	local frame
	local okFrame, frameValue = pcall(function()
		if root:IsA("Model") then return root:GetPivot() end
		if root:IsA("BasePart") then return root.CFrame end
		return CFrame.new(seatPosition or Vector3.zero)
	end)
	if okFrame then frame = frameValue else frame = CFrame.new(seatPosition or Vector3.zero) end
	local ok, descendants = pcall(function() return root:GetDescendants() end)
	if not ok then return nil end
	local candidates = {}
	for _, inst in ipairs(descendants) do
		if inst:IsA("BasePart") then
			local sx, sz, sy = inst.Size.X, inst.Size.Z, inst.Size.Y
			local small = math.min(sx, sz)
			local ratio = sx / math.max(sz, 0.001)
			if small >= 0.25 and small <= 4.5 and sy <= small * 0.5 and ratio >= 0.65 and ratio <= 1.5 then
				if not seatPosition or (inst.Position - seatPosition).Magnitude <= 55 then
					local lp = frame:PointToObjectSpace(inst.Position)
					candidates[#candidates + 1] = {obj = inst, x = lp.X, y = lp.Y, z = lp.Z}
				end
			end
		end
	end
	if #candidates < 48 then return nil end
	local bestLayer, bestCount = nil, 0
	for _, a in ipairs(candidates) do
		local layer = {}
		for _, b in ipairs(candidates) do if math.abs(b.y - a.y) <= 0.22 then layer[#layer + 1] = b end end
		if #layer > bestCount then bestLayer, bestCount = layer, #layer end
	end
	if not bestLayer or bestCount < 48 then return nil end
	local function centers(key)
		local values = {}
		for _, item in ipairs(bestLayer) do values[#values + 1] = item[key] end
		table.sort(values)
		local groups = {}
		for _, value in ipairs(values) do
			if #groups == 0 or math.abs(value - groups[#groups].mean) > 0.06 then
				groups[#groups + 1] = {sum = value, count = 1, mean = value}
			else
				local g = groups[#groups]; g.sum += value; g.count += 1; g.mean = g.sum / g.count
			end
		end
		-- مراكز مربعات الرقعة تتكرر عادةً ثماني مرات لكل محور؛ تجاهل مراكز القطع/الزينة المنفردة.
		local out = {}
		for _, g in ipairs(groups) do
			if g.count >= 4 then out[#out + 1] = g.mean end
		end
		return out
	end
	local xs, zs = centers("x"), centers("z")
	if #xs ~= 8 or #zs ~= 8 then return nil end
	local xStep, zStep = math.abs(xs[2] - xs[1]), math.abs(zs[2] - zs[1])
	if xStep < 0.2 or zStep < 0.2 then return nil end
	local grid, used = {}, {}
	for r = 1, 8 do grid[r] = {} end
	for _, item in ipairs(bestLayer) do
		local ci, ri, dx, dz = nil, nil, math.huge, math.huge
		for i, x in ipairs(xs) do local d = math.abs(item.x - x); if d < dx then ci, dx = i, d end end
		for i, z in ipairs(zs) do local d = math.abs(item.z - z); if d < dz then ri, dz = i, d end end
		local key = tostring(ri) .. ":" .. tostring(ci)
		if ci and ri and dx <= xStep * 0.28 and dz <= zStep * 0.28 and not used[key] then
			used[key] = true; grid[ri][ci] = {obj = item.obj, pos = item.obj.Position}
		end
	end
	local count = 0; for r = 1, 8 do for c = 1, 8 do if grid[r][c] then count += 1 end end end
	if count < 56 then return nil end
	return grid
end

function uiBoard.sideFromText(value)
	local raw = string.lower(tostring(value or ""))
	local code = raw:match("^([wb])[pnbrqk]$")
	if code == "w" then return "White" elseif code == "b" then return "Black" end
	local n = normInstanceName(value)
	if string.find(n, "white", 1, true) or string.find(n, "light", 1, true) then return "White" end
	if string.find(n, "black", 1, true) or string.find(n, "dark", 1, true) then return "Black" end
	if n:sub(1, 1) == "w" and getPieceType(n) then return "White" end
	if n:sub(1, 1) == "b" and getPieceType(n) then return "Black" end
	return nil
end

function uiBoard.sideFromObjectColor(obj)
	local parts = {}
	if obj:IsA("BasePart") then
		parts[1] = obj
	elseif obj:IsA("Model") then
		local ok, descendants = pcall(function() return obj:GetDescendants() end)
		if ok then
			for _, d in ipairs(descendants) do
				if d:IsA("BasePart") and d.Transparency < 0.8 then parts[#parts + 1] = d end
				if #parts >= 12 then break end
			end
		end
	end
	if #parts == 0 then return nil end
	local total, n = 0, 0
	for _, part in ipairs(parts) do
		local color = part.Color
		local hi = math.max(color.R, color.G, color.B)
		local lo = math.min(color.R, color.G, color.B)
		if (hi - lo) <= 0.28 then
			total += 0.2126 * color.R + 0.7152 * color.G + 0.0722 * color.B
			n += 1
		end
	end
	if n == 0 then return nil end
	local lum = total / n
	if lum >= 0.76 then return "White" end
	if lum <= 0.18 then return "Black" end
	return nil
end

function uiBoard.getSpatialPieceType(obj)
	local t = getPieceType(obj.Name)
	if t then return t end
	local attrs = {"ChessPieceType", "PieceType", "Piece", "Type"}
	for _, attr in ipairs(attrs) do
		local value
		pcall(function() value = obj:GetAttribute(attr) end)
		if value ~= nil then
			local raw = string.lower(tostring(value))
			local byLetter = {p = "Pawn", n = "Knight", b = "Bishop", r = "Rook", q = "Queen", k = "King"}
			t = byLetter[raw] or getPieceType(raw)
			if t then return t end
		end
	end
	return nil
end

function uiBoard.getSpatialPieceSide(obj, tableRoot)
	local cur = obj
	while cur and cur ~= tableRoot do
		local side = uiBoard.sideFromText(cur.Name)
		if side then return side end
		for _, attr in ipairs({"Side", "Team", "PieceColor", "ChessSide"}) do
			local value
			pcall(function() value = cur:GetAttribute(attr) end)
			side = uiBoard.sideFromText(value)
			if side then return side end
		end
		cur = cur.Parent
	end
	return uiBoard.sideFromObjectColor(obj)
end

function uiBoard.isUnderNamedSeat(obj)
	local cur = obj
	while cur and cur ~= workspace do
		local n = normInstanceName(cur.Name)
		if string.find(n, "chair", 1, true) or string.find(n, "seat", 1, true) then return true end
		cur = cur.Parent
	end
	return false
end

function uiBoard.collectSpatialPieceRecords(tableRoot, tiles)
	local records, seen = {}, {}
	local tileSpacing = uiBoard.computeTileSpacing(tiles)
	local maxSnap = tileSpacing * 0.62
	local function considerObject(inst)
		if not inst or not (inst:IsA("Model") or inst:IsA("BasePart")) then return end
		local pType = uiBoard.getSpatialPieceType(inst)
		if not pType then return end
		local obj, parent = inst, inst.Parent
		while parent and parent ~= workspace do
			if parent:IsA("Model") and uiBoard.getSpatialPieceType(parent) then obj = parent end
			if parent == tableRoot then break end
			parent = parent.Parent
		end
		if seen[obj] then return end
		seen[obj] = true
		local pos = getPartPos(obj)
		if pos then
			local _, _, dist = uiBoard.nearestTileDist(tiles, pos)
			if dist and dist <= maxSnap then
				local side = uiBoard.getSpatialPieceSide(obj, tableRoot)
				records[#records + 1] = {obj = obj, type = uiBoard.getSpatialPieceType(obj) or pType, side = side}
			end
		end
	end
	local function scanRoot(scanRoot)
		if not scanRoot then return end
		local okScan, descendants = pcall(function() return scanRoot:GetDescendants() end)
		if not okScan then return end
		local scanLimit = math.min(#descendants, 6000)
		for index = 1, scanLimit do considerObject(descendants[index]) end
	end
	local function countSides()
		local w, b = 0, 0
		for _, rec in ipairs(records) do
			if rec.side == "White" then w += 1 elseif rec.side == "Black" then b += 1 end
		end
		return w, b
	end
	local function scanNearbyParts()
		-- بحث مكاني محدود حول اللوحة بدلاً من GetDescendants على Workspace بالكامل.
		local center, total = Vector3.zero, 0
		for r = 1, 8 do
			for c = 1, 8 do
				local tile = tiles[r] and tiles[r][c]
				if tile and tile.pos then center += tile.pos; total += 1 end
			end
		end
		if total < 56 then return end
		center = center / total
		local radius = math.max(8, tileSpacing * 6.2 + 2)
		local okNearby, nearbyParts = pcall(function()
			local params = OverlapParams.new()
			params.FilterType = Enum.RaycastFilterType.Exclude
			params.FilterDescendantsInstances = {player.Character}
			params.MaxParts = 1200
			return workspace:GetPartBoundsInRadius(center, radius, params)
		end)
		if okNearby and type(nearbyParts) == "table" then
			for _, part in ipairs(nearbyParts) do considerObject(part) end
		end
	end

	scanRoot(tableRoot)
	local localWhite, localBlack = countSides()
	if localWhite == 0 or localBlack == 0 then
		scanNearbyParts()
		localWhite, localBlack = countSides()
	end
	-- احتياط أخير داخل مجلد الأب فقط، وبحد 6000 عنصر. لا نفحص Workspace كاملاً بشكل دوري.
	if (localWhite == 0 or localBlack == 0) and tableRoot.Parent and tableRoot.Parent ~= workspace then
		scanRoot(tableRoot.Parent)
	end
	return records
end

function uiBoard.buildPhysicalTableAdapter(tableRoot)
	if not isContainer(tableRoot) then return nil end
	local char = player.Character
	local hum = char and char:FindFirstChildWhichIsA("Humanoid")
	local seat = hum and hum.SeatPart
	local seatPos = seat and seat.Position or nil
	local boardRoot = uiBoard.findBoardContainer(tableRoot) or tableRoot
	local namedTiles = uiBoard.buildNamedPhysicalTiles(boardRoot) or uiBoard.buildNamedPhysicalTiles(tableRoot)
	local geometryTiles = uiBoard.buildGeometryPhysicalTiles(boardRoot, seatPos) or uiBoard.buildGeometryPhysicalTiles(tableRoot, seatPos)
	local surface = uiBoard.getBoardSurface(boardRoot, seatPos) or uiBoard.getBoardSurface(tableRoot, seatPos)
	local parentScope = tableRoot.Parent
	if not namedTiles and not geometryTiles and not surface and parentScope and parentScope ~= workspace then
		local nearbyBoardRoot = uiBoard.findBoardContainer(parentScope)
		if nearbyBoardRoot then
			namedTiles = uiBoard.buildNamedPhysicalTiles(nearbyBoardRoot)
			geometryTiles = uiBoard.buildGeometryPhysicalTiles(nearbyBoardRoot, seatPos)
			surface = uiBoard.getBoardSurface(nearbyBoardRoot, seatPos)
		else
			-- لا نمزج أسماء مربعات عدة طاولات من المجلد الأب؛ نختار فقط سطحاً قريباً من المقعد.
			surface = uiBoard.getBoardSurface(parentScope, seatPos)
		end
	end
	local tiles = namedTiles or geometryTiles or uiBoard.buildSyntheticTiles(surface)
	if not tiles then
		local childNames, surfaceSamples = {}, {}
		for _, ch in ipairs(tableRoot:GetChildren()) do
			if #childNames >= 16 then break end
			childNames[#childNames + 1] = ch.Name .. "[" .. ch.ClassName .. "]"
		end
		local okDesc, descendants = pcall(function() return tableRoot:GetDescendants() end)
		if okDesc then
			for _, inst in ipairs(descendants) do
				if inst:IsA("BasePart") and (#surfaceSamples < 8) then
					local n = normInstanceName(inst.Name)
					if uiBoard.partLooksLikeBoardSurface(inst) or string.find(n, "board", 1, true) or string.find(n, "tile", 1, true) or string.find(n, "square", 1, true) then
						surfaceSamples[#surfaceSamples + 1] = inst.Name .. "(" .. string.format("%.1fx%.1fx%.1f", inst.Size.X, inst.Size.Y, inst.Size.Z) .. ")"
					end
				end
			end
		end
		lastTableScanReason = "تم ربط المقعد بجذر " .. tableRoot.Name .. " لكن تعذر بناء شبكة 8x8. Children=" .. table.concat(childNames, ",") .. " | BoardPartSamples=" .. table.concat(surfaceSamples, ",")
		return nil
	end
	local pieceScope = tableRoot
	local records = uiBoard.collectSpatialPieceRecords(pieceScope, tiles)
	local white, black = 0, 0
	for _, rec in ipairs(records) do if rec.side == "White" then white += 1 elseif rec.side == "Black" then black += 1 end end
	if white < 1 or black < 1 then
		local samples = {}
		for _, rec in ipairs(records) do
			if #samples >= 10 then break end
			samples[#samples + 1] = tostring(rec.obj and rec.obj.Name or "?") .. ":" .. tostring(rec.type or "?") .. "/" .. tostring(rec.side or "side?")
		end
		lastTableScanReason = "تم العثور على الرقعة، لكن تصنيف القطع غير مكتمل: White=" .. white .. ", Black=" .. black .. ". PieceSamples=" .. table.concat(samples, ",") .. ". يلزم أسماء/سمات قطع أو ألوان واضحة."
		return nil
	end
	lastTableScanReason = "Physical adapter: root=" .. tableRoot:GetFullName() .. ", board=" .. (surface and surface:GetFullName() or "named/geometric 8x8 grid") .. ", tiles=8x8, pieces=" .. #records .. ", white=" .. white .. ", black=" .. black .. ", sourceScope=" .. pieceScope:GetFullName()
	return {mode = "physical", searchRoot = tableRoot, tableRoot = tableRoot, chessFolder = tableRoot,
		boardFolder = surface or boardRoot, tiles = tiles, spatialPieces = records, pieceRefreshAt = tick(), pieceScope = pieceScope}
end

function uiBoard.fullBoardScan(tableModel)
	if type(tableModel) == "table" and tableModel.__caUIBoard then return uiBoard.scan(tableModel) end
	local adapter = tableAdapterCache[tableModel]
	local adapterValid = false
	if adapter and adapter.mode == "physical" then
		adapterValid = adapter.searchRoot == tableModel and tableModel.Parent ~= nil
		if adapterValid and adapter.tiles then
			for _, rc in ipairs({{1, 1}, {8, 8}}) do
				local cell = adapter.tiles[rc[1]] and adapter.tiles[rc[1]][rc[2]]
				if not cell or not cell.obj or not cell.obj.Parent then adapterValid = false; break end
			end
		end
	elseif adapter and adapter.boardFolder and adapter.boardFolder.Parent ~= nil then
		local okInside, inside = pcall(function() return adapter.boardFolder:IsDescendantOf(tableModel) end)
		adapterValid = okInside and inside == true
	end
	if not adapterValid then
		adapter = resolveTableAdapter(tableModel)
		if not adapter then adapter = uiBoard.buildPhysicalTableAdapter(tableModel) end
		if adapter then tableAdapterCache[tableModel] = adapter end
	elseif adapter.mode == "physical" and (not adapter.tiles or not adapter.spatialPieces) then
		adapter = uiBoard.buildPhysicalTableAdapter(tableModel)
		if adapter then tableAdapterCache[tableModel] = adapter end
	end
	if not adapter then
		if lastTableScanReason == "" then lastTableScanReason = "تم العثور على مرشح، لكن لم تُعرف بنية اللوحة والقطع." end
		return nil
	end
	local chessFolder = adapter.chessFolder
	local tiles = (adapter.mode == "physical") and adapter.tiles or uiBoard.getTiles(chessFolder, adapter.boardFolder)
	if not tiles then
		lastTableScanReason = "تم العثور على مرشح اللوحة، لكن تعذر تحديد خاناتها الثماني والستين بطريقة موثوقة."
		return nil
	end
	lastTableScanReason = ""

	local sqDist = uiBoard.computeTileSpacing(tiles)
	local maxSnap = sqDist * 0.62

	local raw = {}
	for r = 1, 8 do raw[r] = {} end
	local deadCount, offBoard, collisions = 0, 0, 0
	local collisionDetails = {}
	local unknownOnBoard, unknownOff = {}, 0

	if adapter.mode == "physical" then
		-- حدّث قائمة القطع على فترات متباعدة لتلتقط الترقية/إعادة إنشاء القطع دون مسح Workspace كل إطار.
		if not adapter.pieceRefreshAt or tick() - adapter.pieceRefreshAt >= 2.0 then
			local refreshed = uiBoard.collectSpatialPieceRecords(adapter.pieceScope or tableModel, tiles)
			if #refreshed > 0 then adapter.spatialPieces = refreshed end
			adapter.pieceRefreshAt = tick()
		end
		for _, recPiece in ipairs(adapter.spatialPieces or {}) do
			local pieceObj = recPiece.obj
			if pieceObj and pieceObj.Parent and not isPieceDead(pieceObj) then
				local pType = uiBoard.getSpatialPieceType(pieceObj) or recPiece.type
				local side = uiBoard.getSpatialPieceSide(pieceObj, tableModel) or recPiece.side
				local pPos = getPartPos(pieceObj)
				if pType and side and pPos then
					local bestR, bestC, bestD = uiBoard.nearestTileDist(tiles, pPos)
					if bestR and bestD <= maxSnap then
						local cur = raw[bestR][bestC]
						if cur then
							collisions += 1
							collisionDetails[#collisionDetails + 1] = sqName(bestR, bestC) .. ": " .. tostring(cur.name) .. " + " .. tostring(pieceObj.Name)
						end
						if not cur or bestD < cur._dist then
							raw[bestR][bestC] = {obj = pieceObj, name = pieceObj.Name, type = pType,
							color = side, pos = pPos, _dist = bestD}
						end
					else
						offBoard += 1
					end
				elseif pPos then
					local _, _, nearest = uiBoard.nearestTileDist(tiles, pPos)
					if nearest <= maxSnap then unknownOnBoard[#unknownOnBoard + 1] = tostring(pieceObj.Name) .. " (unknown type/side)" end
				end
			end
		end
	else
	for _, side in ipairs({"White", "Black"}) do
		local sideFolder = (side == "White") and adapter.whiteFolder or adapter.blackFolder
		if sideFolder then
			local pieceRoots = {sideFolder}
			for _, nested in ipairs(sideFolder:GetChildren()) do
				local nestedName = normInstanceName(nested.Name)
				if isContainer(nested) and (nestedName == "pieces" or nestedName == "figures" or nestedName == "chesspieces") then
					pieceRoots[#pieceRoots + 1] = nested
				end
			end
			local seenPieceObjects = {}
			for _, pieceRoot in ipairs(pieceRoots) do
			for _, pieceObj in ipairs(pieceRoot:GetChildren()) do
			if not seenPieceObjects[pieceObj] then
			seenPieceObjects[pieceObj] = true
				local pType = getPieceType(pieceObj.Name)
				local pPos = getPartPos(pieceObj)
				if pType and pPos then
					if isPieceDead(pieceObj) then
						deadCount += 1
					else
						local bestR, bestC, bestD = uiBoard.nearestTileDist(tiles, pPos)
						if bestR and bestD <= maxSnap then
							local cur = raw[bestR][bestC]
							if cur then
								collisions += 1
								collisionDetails[#collisionDetails + 1] = sqName(bestR, bestC) .. ": " .. tostring(cur.name) .. " + " .. tostring(pieceObj.Name)
							end
							if not cur or bestD < cur._dist then
								raw[bestR][bestC] = {obj = pieceObj, name = pieceObj.Name, type = pType,
									color = side, pos = pPos, _dist = bestD}
							end
						else
							offBoard += 1
						end
					end
				elseif pPos and (pieceObj:IsA("BasePart") or pieceObj:IsA("Model")) and not isPieceDead(pieceObj) then
					local _, _, nearest = uiBoard.nearestTileDist(tiles, pPos)
					if nearest <= maxSnap then
						unknownOnBoard[#unknownOnBoard + 1] = side .. "/" .. pieceObj.Name
					else
						unknownOff += 1
					end
				end
			end
			end
			end
		end
	end
	end -- adapter.mode ~= "physical"

	local wSum, wCnt, bSum, bCnt = 0, 0, 0, 0
	for r = 1, 8 do
		for c = 1, 8 do
			local p = raw[r][c]
			if p then
				if p.color == "White" then wSum += r; wCnt += 1 else bSum += r; bCnt += 1 end
			end
		end
	end
	local live = wCnt + bCnt
	if live < 2 then
		lastTableScanReason = "تمت قراءة الخانات لكن لم تُكتشف قطعتان شطرنج معروفتان على الأقل ضمن مجلدي اللونين."
		return nil
	end

	local orientKey = tableStableKey(tableModel)
	local rec = orientStore[orientKey]
	if not rec then
		-- ترحيل إعداد اتجاه محفوظ من الإصدارات التي كانت تستخدم اسم الطاولة فقط.
		rec = orientStore[tableModel.Name]
		if rec then orientStore[orientKey] = rec end
	end
	local wAvg = (wCnt > 0) and (wSum / wCnt) or 2
	local bAvg = (bCnt > 0) and (bSum / bCnt) or 7
	local matches = {}
	if live == 32 then
		for _, fr in ipairs({false, true}) do
			for _, fc in ipairs({false, true}) do
				if isStartPosition(uiBoard.buildLogical(raw, fr, fc)) then matches[#matches + 1] = {fr, fc} end
			end
		end
	end
	if #matches == 1 then
		rec = {flipRows = matches[1][1], flipCols = matches[1][2], userRows = false, userCols = false,
			confirmed = true, how = "standard start position (full 32-piece match)"}
		orientStore[orientKey] = rec
	elseif not rec then
		rec = {flipRows = wAvg > bAvg, flipCols = false, userRows = false, userCols = false,
			confirmed = false, how = "UNCONFIRMED guess (rows from piece average, columns unknown)"}
		orientStore[orientKey] = rec
	end
	local flipRows = (rec.flipRows ~= rec.userRows)
	local flipCols = (rec.flipCols ~= rec.userCols)

	local board = {}
	for r = 1, 8 do board[r] = {} end
	local whiteCount, blackCount = 0, 0
	for r = 1, 8 do
		for c = 1, 8 do
			local p = raw[r][c]
			if p then
				local lr = flipRows and (9 - r) or r
				local lc = flipCols and (9 - c) or c
				board[lr][lc] = p
				if p.color == "White" then whiteCount += 1 else blackCount += 1 end
			end
		end
	end

	return board, {
		tiles = tiles, flipRows = flipRows, flipCols = flipCols,
		deadCount = deadCount, offBoard = offBoard, collisions = collisions, collisionDetails = collisionDetails,
		unknownOnBoard = unknownOnBoard, unknownOff = unknownOff, liveCount = live,
		whiteCount = whiteCount, blackCount = blackCount, sqDist = sqDist, orientRec = rec,
	}
end

local function logicalToRealTile(r, c, info)
	local realR = info.flipRows and (9 - r) or r
	local realC = info.flipCols and (9 - c) or c
	local entry = info.tiles[realR] and info.tiles[realR][realC]
	return entry and entry.obj or nil, entry and entry.pos or nil, entry
end

local highlightFolder = workspace:FindFirstChild("ChessHintVisuals")
if highlightFolder then highlightFolder:Destroy() end
highlightFolder = Instance.new("Folder")
highlightFolder.Name = "ChessHintVisuals"
highlightFolder.Parent = workspace

local function showVisualHint(pieceObj, gridInfo, r2, c2)
	highlightFolder:ClearAllChildren()
	if gridInfo and gridInfo.uiBoard then
		local _, _, tileEntry = logicalToRealTile(r2, c2, gridInfo)
		if tileEntry then uiBoard.showArrow(pieceObj, tileEntry, gridInfo) else uiBoard.clearArrow() end
		return
	else
		uiBoard.clearArrow()
	end
	if pieceObj and not isPieceDead(pieceObj) then
		local hl = Instance.new("Highlight")
		hl.FillColor = Color3.fromRGB(0, 255, 140)
		hl.OutlineColor = Color3.fromRGB(255, 255, 255)
		hl.FillTransparency = 0.35
		hl.Adornee = pieceObj
		hl.Parent = highlightFolder
	end
	local _, targetPos = logicalToRealTile(r2, c2, gridInfo)
	if targetPos then
		local s = (gridInfo.sqDist or 1.2) * 0.72
		local marker = Instance.new("Part")
		marker.Shape = Enum.PartType.Cylinder
		marker.Size = Vector3.new(0.15, s, s)
		marker.CFrame = CFrame.new(targetPos + Vector3.new(0, 0.08, 0)) * CFrame.Angles(0, 0, math.rad(90))
		marker.Anchored = true
		marker.CanCollide = false
		marker.Material = Enum.Material.Neon
		marker.Color = Color3.fromRGB(0, 220, 255)
		marker.Transparency = 0.25
		marker.Parent = highlightFolder
	end
end

local function boardSig(board)
	local parts = {}
	for r = 1, 8 do
		for c = 1, 8 do
			local p = board[r][c]
			if p then parts[#parts + 1] = r .. c .. p.color .. p.type end
		end
	end
	return table.concat(parts, "|")
end

local function stableScan(tbl)
	local prevSig
	for _ = 1, 8 do
		local board, grid = uiBoard.fullBoardScan(tbl)
		if not board then
			local reason = (lastTableScanReason ~= "") and lastTableScanReason or "تعذّر مسح الرقعة."
			return nil, nil, reason .. " | " .. lastDiscoveryReport
		end
		local unknown = table.clone(grid.unknownOnBoard or {})
		table.sort(unknown)
		local sig = boardSig(board)
			.. "|C:" .. tostring(grid.collisions or 0)
			.. "|U:" .. table.concat(unknown, ",")
			.. "|O:" .. tostring(grid.offBoard or 0)
		if sig == prevSig then return board, grid, nil, boardSig(board) end
		prevSig = sig
		task.wait(0.16)
	end
	return nil, nil, "الرقعة أو القطع لم تستقر بعد — انتظر انتهاء الحركة وأعد المسح"
end

local function asciiBoard(board)
	local lines = {}
	for r = 8, 1, -1 do
		local row = r .. " "
		for c = 1, 8 do
			local p = board[r][c]
			if p then
				local ch = PIECE_CHAR[p.type]
				row ..= ((p.color == "White") and ch or string.lower(ch)) .. " "
			else
				row ..= ". "
			end
		end
		lines[#lines + 1] = row
	end
	lines[#lines + 1] = "  a b c d e f g h"
	return table.concat(lines, "\n")
end

-- تتبع سجل النقلات عندما يبدأ المسح من وضعية البداية أو من سجل متسلسل قانوني
-- لا يخمن حقوق التبييت أو En passant من مواقع القطع وحدها أبداً
local function sameBoardPieces(b1, b2)
	for r = 1, 8 do
		for c = 1, 8 do
			local p1, p2 = b1[r][c], b2[r][c]
			if (p1 == nil) ~= (p2 == nil) then return false end
			if p1 and (p1.color ~= p2.color or p1.type ~= p2.type) then return false end
		end
	end
	return true
end

local function makeKingStateFromBoard(board, castle, ep)
	local st = {
		wK = castle.K and true or false, wQ = castle.Q and true or false,
		bK = castle.k and true or false, bQ = castle.q and true or false,
		kr = {White = 1, Black = 8}, kc = {White = 5, Black = 5}, ep = ep,
	}
	for r = 1, 8 do
		for c = 1, 8 do
			local p = board[r][c]
			if p and p.type == "King" then st.kr[p.color] = r; st.kc[p.color] = c end
		end
	end
	return st
end

local function updateHistoryTracker(tableName, board, sig)
	if isStartPosition(board) then
		historyStore[tableName] = {
			sig = sig,
			board = copyBoard(board),
			castle = {K = true, Q = true, k = true, q = true},
			castleKnown = true,
			ep = nil,
			epKnown = true,
			nextTurn = "White",
			movesCount = 0,
			halfmoveClock = 0,
			fullmoveNumber = 1,
		}
		return historyStore[tableName]
	end

	local tr = historyStore[tableName]
	if not tr then return nil end
	if tr.sig == sig then return tr end

	local side = tr.nextTurn
	if not side then
		historyStore[tableName] = nil
		return nil
	end
	local stTry = makeKingStateFromBoard(tr.board, tr.castle, tr.ep)

	-- محاولة إثبات نقلة قانونية واحدة تفصل الوضعية السابقة المؤكدة عن الحالية
	local matchedState, matchedMove, matchedCount = nil, nil, 0
	for _, m in ipairs(legalMoves(tr.board, stTry, side)) do
		local b2 = copyBoard(tr.board)
		local s2 = copyState(stTry)
		makeMove(b2, s2, m)
		if sameBoardPieces(b2, board) then
			matchedCount += 1
			matchedState = {board = b2, st = s2}
			matchedMove = m
		end
	end

	if matchedCount == 1 and matchedState then
		local movedPiece = tr.board[matchedMove.r1][matchedMove.c1]
		local capturedPiece = tr.board[matchedMove.r2][matchedMove.c2]
		if (movedPiece and movedPiece.type == "Pawn") or capturedPiece or matchedMove.isEP then
			tr.halfmoveClock = 0
		else
			tr.halfmoveClock = (tr.halfmoveClock or 0) + 1
		end
		tr.fullmoveNumber = (tr.fullmoveNumber or 1) + ((side == "Black") and 1 or 0)
		tr.sig = sig
		tr.board = matchedState.board
		tr.castle = {K = matchedState.st.wK, Q = matchedState.st.wQ, k = matchedState.st.bK, q = matchedState.st.bQ}
		tr.castleKnown = true
		tr.ep = matchedState.st.ep
		tr.epKnown = true
		tr.nextTurn = OPP[side]
		tr.movesCount += 1
		return tr
	end

	-- إذا فشل التطابق لنقلة واحدة، نجرب تطابقاً فريداً لنقلتين متتاليتين مع عدم الجزم بـ EP عند التعدد
	local oppSide = OPP[side]
	local twoMatch, twoCount = nil, 0
	for _, m1 in ipairs(legalMoves(tr.board, stTry, side)) do
		local bMid = copyBoard(tr.board)
		local sMid = copyState(stTry)
		makeMove(bMid, sMid, m1)
		for _, m2 in ipairs(legalMoves(bMid, sMid, oppSide)) do
			local bEnd = copyBoard(bMid)
			local sEnd = copyState(sMid)
			makeMove(bEnd, sEnd, m2)
			if sameBoardPieces(bEnd, board) then
				twoCount += 1
				twoMatch = {board = bEnd, st = sEnd, firstMove = m1, secondMove = m2, middleBoard = bMid}
			end
		end
	end

	if twoCount == 1 and twoMatch then
		local halfmove = tr.halfmoveClock or 0
		local fullmove = tr.fullmoveNumber or 1
		local firstPiece = tr.board[twoMatch.firstMove.r1][twoMatch.firstMove.c1]
		local firstCapture = tr.board[twoMatch.firstMove.r2][twoMatch.firstMove.c2]
		if (firstPiece and firstPiece.type == "Pawn") or firstCapture or twoMatch.firstMove.isEP then
			halfmove = 0
		else
			halfmove += 1
		end
		if side == "Black" then fullmove += 1 end
		local secondPiece = twoMatch.middleBoard[twoMatch.secondMove.r1][twoMatch.secondMove.c1]
		local secondCapture = twoMatch.middleBoard[twoMatch.secondMove.r2][twoMatch.secondMove.c2]
		if (secondPiece and secondPiece.type == "Pawn") or secondCapture or twoMatch.secondMove.isEP then
			halfmove = 0
		else
			halfmove += 1
		end
		if oppSide == "Black" then fullmove += 1 end
		tr.halfmoveClock, tr.fullmoveNumber = halfmove, fullmove
		tr.sig = sig
		tr.board = twoMatch.board
		tr.castle = {K = twoMatch.st.wK, Q = twoMatch.st.wQ, k = twoMatch.st.bK, q = twoMatch.st.bQ}
		tr.castleKnown = true
		tr.ep = twoMatch.st.ep
		tr.epKnown = true -- unique legal two-ply transition proves whether an EP square exists
		tr.nextTurn = side
		tr.movesCount += 2
		return tr
	end

	-- إذا قفزت المباراة أكثر من ذلك أو تعددت الاحتمالات: نفقد اليقين ولا نخمن
	historyStore[tableName] = nil
	return nil
end

----------------------------------------------------------------------
-- الدور من الساعة (إن كانت تعمل)
----------------------------------------------------------------------
local function findPath(root, names)
	local cur = root
	for _, n in ipairs(names) do
		cur = cur and cur:FindFirstChild(n)
	end
	return cur
end

local function readClock(tbl, side)
	if type(tbl) == "table" and tbl.__caUIBoard then return uiBoard.readClock(tbl, side) end
	local node = findPath(tbl, {"Clock", "TableClock", side .. "Screen", "Display", "Time"})
	if not node then return nil end
	if node:IsA("NumberValue") or node:IsA("IntValue") then return node.Value end
	local txt
	if node:IsA("TextLabel") or node:IsA("TextButton") or node:IsA("TextBox") then
		txt = node.Text
	elseif node:IsA("StringValue") then
		txt = node.Value
	else
		local inner = node:FindFirstChildWhichIsA("TextLabel", true)
		txt = inner and inner.Text
	end
	if type(txt) ~= "string" then return nil end
	local nums = {}
	for n in string.gmatch(txt, "%d+") do nums[#nums + 1] = tonumber(n) end
	if #nums == 2 then return nums[1] * 60 + nums[2] end
	if #nums == 3 then return nums[1] * 3600 + nums[2] * 60 + nums[3] end
	return nil
end

local function detectTurnFromClock(tbl)
	local w0, b0 = readClock(tbl, "White"), readClock(tbl, "Black")
	if not w0 and not b0 then return nil, "الساعة غير مقروءة (--:--)" end
	local t0 = tick()
	while tick() - t0 < 1.8 do
		task.wait(0.25)
		local w1, b1 = readClock(tbl, "White"), readClock(tbl, "Black")
		if w0 and w1 and w1 < w0 then return "White" end
		if b0 and b1 and b1 < b0 then return "Black" end
	end
	return nil, "الساعة لا تتحرك"
end

----------------------------------------------------------------------
-- فحص سلامة الوضعية والقواعد
----------------------------------------------------------------------
local function validatePosition(board, castle)
	local cnt = {White = {total = 0}, Black = {total = 0}}
	local wr, wc, br, bc
	for r = 1, 8 do
		for c = 1, 8 do
			local p = board[r][c]
			if p then
				local k = cnt[p.color]
				k.total += 1
				k[p.type] = (k[p.type] or 0) + 1
				if p.type == "Pawn" and (r == 1 or r == 8) then
					return false, "بيدق على الصف الأول/الثامن (" .. sqName(r, c) .. ")"
				elseif p.type == "King" then
					if p.color == "White" then wr, wc = r, c else br, bc = r, c end
				end
			end
		end
	end
	for _, col in ipairs({"White", "Black"}) do
		local k = cnt[col]
		if (k.King or 0) ~= 1 then return false, "عدد ملوك " .. col .. " = " .. tostring(k.King or 0) end
		if k.total > 16 then return false, col .. " لديه أكثر من 16 قطعة" end
		if (k.Pawn or 0) > 8 then return false, col .. " لديه أكثر من 8 بيادق" end
		local extra = math.max(0, (k.Queen or 0) - 1) + math.max(0, (k.Rook or 0) - 2)
			+ math.max(0, (k.Bishop or 0) - 2) + math.max(0, (k.Knight or 0) - 2)
		if extra > 8 - (k.Pawn or 0) then
			return false, col .. " لديه " .. tostring(extra) .. " قطعة زائدة لا تفسّرها الترقيات"
		end
	end
	if not wr or not br then return false, "أحد الملكين غير موجود على الرقعة" end
	if math.abs(wr - br) <= 1 and math.abs(wc - bc) <= 1 then return false, "الملكان متجاوران" end
	local function isP(r, c, color, typ)
		local p = board[r][c]
		return p and p.color == color and p.type == typ
	end
	if castle.K and not (isP(1, 5, "White", "King") and isP(1, 8, "White", "Rook")) then return false, "تبييت K لا يطابق مواقع الملك/الرخ" end
	if castle.Q and not (isP(1, 5, "White", "King") and isP(1, 1, "White", "Rook")) then return false, "تبييت Q لا يطابق مواقع الملك/الرخ" end
	if castle.k and not (isP(8, 5, "Black", "King") and isP(8, 8, "Black", "Rook")) then return false, "تبييت k لا يطابق مواقع الملك/الرخ" end
	if castle.q and not (isP(8, 5, "Black", "King") and isP(8, 1, "Black", "Rook")) then return false, "تبييت q لا يطابق مواقع الملك/الرخ" end
	return true
end

local function buildState(board, castle)
	return makeKingStateFromBoard(board, castle, nil)
end

local function possibleCastle(board)
	local function isP(r, c, color, typ)
		local p = board[r][c]
		return p and p.color == color and p.type == typ
	end
	local wk = isP(1, 5, "White", "King")
	local bk = isP(8, 5, "Black", "King")
	return {
		K = (wk and isP(1, 8, "White", "Rook")) and true or false,
		Q = (wk and isP(1, 1, "White", "Rook")) and true or false,
		k = (bk and isP(8, 8, "Black", "Rook")) and true or false,
		q = (bk and isP(8, 1, "Black", "Rook")) and true or false,
	}
end

local function possibleEP(board, turn)
	local enemy = OPP[turn]
	local epRank = (turn == "White") and 6 or 3
	local pawnRank = (turn == "White") and 5 or 4
	local startRank = (turn == "White") and 7 or 2
	local function isPawn(r, c, color)
		local p = board[r][c]
		return p and p.type == "Pawn" and p.color == color
	end
	local files = {}
	for f = 1, 8 do
		if (not board[epRank][f]) and (not board[startRank][f]) and isPawn(pawnRank, f, enemy)
			and ((f > 1 and isPawn(pawnRank, f - 1, turn)) or (f < 8 and isPawn(pawnRank, f + 1, turn))) then
			files[#files + 1] = f
		end
	end
	return files
end

local function insufficientMaterial(board)
	local minors, knights = 0, 0
	local bishopColors = {}
	for r = 1, 8 do
		for c = 1, 8 do
			local p = board[r][c]
			if p then
				local t = p.type
				if t == "Pawn" or t == "Rook" or t == "Queen" then return false end
				if t == "Knight" then minors += 1; knights += 1 end
				if t == "Bishop" then minors += 1; bishopColors[(r + c) % 2] = true end
			end
		end
	end
	if minors <= 1 then return true end
	if knights == 0 and not (bishopColors[0] and bishopColors[1]) then return true end
	return false
end

local function validateFEN(fen, board, turn)
	local fields = {}
	for w in string.gmatch(fen, "%S+") do fields[#fields + 1] = w end
	if #fields ~= 6 then return false, "FEN لا يحتوي 6 حقول" end
	local ranks = {}
	for rk in string.gmatch(fields[1], "[^/]+") do ranks[#ranks + 1] = rk end
	if #ranks ~= 8 then return false, "FEN لا يحتوي 8 صفوف" end
	local letter = {p = "Pawn", n = "Knight", b = "Bishop", r = "Rook", q = "Queen", k = "King"}
	for i = 1, 8 do
		local r = 9 - i
		local c = 1
		for ch in string.gmatch(ranks[i], ".") do
			local d = tonumber(ch)
			if d then
				if d < 1 or d > 8 then return false, "رقم فراغ غير صالح في FEN" end
				for _ = 1, d do
					if c > 8 then return false, "صف FEN أطول من 8 خانات" end
					if board[r][c] then return false, "FEN يضع فراغاً مكان قطعة عند " .. sqName(r, c) end
					c += 1
				end
			else
				local lo = string.lower(ch)
				local typ = letter[lo]
				if not typ then return false, "رمز قطعة غير صالح في FEN: " .. ch end
				if c > 8 then return false, "صف FEN أطول من 8 خانات" end
				local p = board[r][c]
				local color = (ch == lo) and "Black" or "White"
				if not p or p.type ~= typ or p.color ~= color then
					return false, "FEN لا يطابق الرقعة عند " .. sqName(r, c)
				end
				c += 1
			end
		end
		if c ~= 9 then return false, "صف FEN لا يساوي 8 خانات" end
	end
	if fields[2] ~= ((turn == "White") and "w" or "b") then return false, "حقل الدور في FEN لا يطابق" end
	local cs = fields[3]
	if cs ~= "-" then
		if not string.match(cs, "^K?Q?k?q?$") then return false, "حقل التبييت في FEN غير صالح" end
		local poss = possibleCastle(board)
		for ch in string.gmatch(cs, ".") do
			if not poss[ch] then return false, "حق تبييت " .. ch .. " في FEN لا يطابق مواقع الملك/الرخ" end
		end
	end
	if fields[4] ~= "-" then
		local f, rk = string.match(fields[4], "^([a-h])([36])$")
		if not f then return false, "en passant في FEN غير صالح" end
		if rk ~= ((turn == "White") and "6" or "3") then return false, "رتبة en passant لا تناسب صاحب الدور" end
		local file = FILE_TO_COL[f]
		local epRow = tonumber(rk)
		local pawnRow = (turn == "White") and 5 or 4
		local originRow = (turn == "White") and 7 or 2
		local advancedPawn = board[pawnRow][file]
		if board[epRow][file] or board[originRow][file]
			or not advancedPawn or advancedPawn.type ~= "Pawn" or advancedPawn.color ~= OPP[turn] then
			return false, "en passant في FEN لا يطابق نقلة بيدق مزدوجة على نفس العمود"
		end
	end
	local hm, fm = tonumber(fields[5]), tonumber(fields[6])
	if not hm or hm < 0 or not fm or fm < 1 then return false, "عدّادا النقلات في FEN غير صالحين" end
	return true
end

----------------------------------------------------------------------
-- طبقة الشبكة والتحليل السحابي ومقارنة النتائج (Delta / iPhone Safe)
----------------------------------------------------------------------
-- الشبكة داخل كتلة مستقلة كي لا نتجاوز حد 200 متغير محلي في الدالة الرئيسية؛ يُصدَّر منها اثنان فقط
local queryEngines, summarizeSources
do
local function pickRequest()
	local cands = {
		{"request", request},
		{"http_request", http_request},
		{"syn.request", syn and syn.request},
		{"http.request", http and http.request},
		{"fluxus.request", fluxus and fluxus.request},
	}
	for _, c in ipairs(cands) do
		if type(c[2]) == "function" then return c[2], c[1] end
	end
	return nil, nil
end

local function httpGetFallback(url)
	local ok, res = pcall(function() return game:HttpGet(url) end)
	if ok and type(res) == "string" then return {StatusCode = 200, Body = res, viaHttpGet = true} end
	diag("HttpGet fallback", res)
	local code = 0
	local msg = string.gsub(tostring(res), "^[^:]*:%d+:%s*", "")
	local explicit = string.match(msg, "[Hh][Tt][Tt][Pp]%s*(%d%d%d)")
	if explicit then code = tonumber(explicit) end
	for n in string.gmatch(code == 0 and msg or "", "%f[%d]%d%d%d%f[%D]") do
		local v = tonumber(n)
		if v >= 400 and v <= 599 then code = v; break end
	end
	return {StatusCode = code, Body = "", viaHttpGet = true}
end

local function httpRequest(opts, timeoutSec)
	local reqFn = pickRequest()
	if not reqFn and opts.Method ~= "GET" then return nil, "no request function (POST unsupported here)" end
	local done, res, err = false, nil, nil
	task.spawn(function()
		local ok, r
		if reqFn then ok, r = pcall(reqFn, opts) else ok, r = true, httpGetFallback(opts.Url) end
		if ok then res = r else err = tostring(r) end
		done = true
	end)
	local t0 = tick()
	while not done and tick() - t0 < timeoutSec do task.wait(0.05) end
	if not done then return nil, "timeout" end
	if err then return nil, err end
	if type(res) ~= "table" then return nil, "bad response object" end
	if res.viaHttpGet and res.StatusCode == 0 then return nil, "no HTTP function available" end
	return res
end

local function parseRetryAfter(res, defaultSec)
	if type(res) ~= "table" or type(res.Headers) ~= "table" then return defaultSec end
	for k, v in pairs(res.Headers) do
		if string.lower(tostring(k)) == "retry-after" then
			local num = tonumber(v)
			if num and num > 0 then
				return math.min(300, math.max(5, math.ceil(num)))
			end
		end
	end
	return defaultSec
end

local function splitUci(str)
	local out = {}
	if type(str) ~= "string" then return out end
	for tok in string.gmatch(str, "%S+") do
		if string.match(tok, "^[a-h][1-8][a-h][1-8][qrbn]?$") then out[#out + 1] = tok end
	end
	return out
end

local function decodeBody(res)
	if type(res) ~= "table" or type(res.Body) ~= "string" or res.Body == "" then return nil end
	local ok, data = pcall(HttpService.JSONDecode, HttpService, res.Body)
	if ok and type(data) == "table" then return data end
	diag("JSON decode", ok and "response is not a table" or string.sub(tostring(data), 1, 80))
	return nil
end

local function statusProblem(res)
	local sc = tonumber(res.StatusCode)
	if not sc then sc = (res.Success == false) and 0 or 200 end
	if sc >= 200 and sc < 300 then return nil end
	if sc == 429 then return "HTTP 429 rate limited", true end
	if sc == 403 then return "HTTP 403 blocked/forbidden", false end
	if sc == 404 then return "HTTP 404 not found", false end
	if sc >= 500 then return "HTTP " .. tostring(sc) .. " server error", false end
	return "HTTP " .. tostring(sc), false
end

-- جميع التقييمات السحابية تُحوَّل إلى منظور الأبيض (White's view)
local function srcLichess(fen, fast)
	local res, herr = httpRequest({Url = "https://lichess.org/api/cloud-eval?multiPv=4&fen=" .. HttpService:UrlEncode(fen), Method = "GET"}, fast and 3 or 4.5)
	if not res then return nil, herr end
	if tonumber(res.StatusCode) == 404 then return nil, "not in cloud cache" end
	local bad, rate = statusProblem(res)
	if bad then return nil, bad, rate and parseRetryAfter(res, 60) or nil end
	local data = decodeBody(res)
	local pv = data and data.pvs and data.pvs[1]
	if not pv or type(pv.moves) ~= "string" then return nil, "no pv in response" end
	local uci = string.match(pv.moves, "^([a-h][1-8][a-h][1-8][qrbn]?)")
	if not uci then return nil, "bad move in response" end
	local alts = {}
	for i = 2, math.min(#data.pvs, 4) do
		local p = data.pvs[i]
		local u = type(p) == "table" and type(p.moves) == "string" and string.match(p.moves, "^([a-h][1-8][a-h][1-8][qrbn]?)")
		if u then alts[#alts + 1] = {uci = u, cp = tonumber(p.cp), mate = tonumber(p.mate)} end
	end
	return {
		uci = uci, cp = tonumber(pv.cp), mate = tonumber(pv.mate),
		depth = tonumber(data.depth) or 0,
		name = "Lichess Cloud (Stockfish)", reliability = 3,
		pv = splitUci(pv.moves), alts = alts,
	}
end

local function srcChessVox(fen, fast)
	local depth = fast and 13 or 16
	local url = "https://chessvox.com/api/v1/best-move?fen=" .. HttpService:UrlEncode(fen) .. "&depth=" .. tostring(depth)
	local res, herr = httpRequest({Url = url, Method = "GET"}, fast and 5 or 8)
	if not res then return nil, herr end
	local bad, rate = statusProblem(res)
	if bad then return nil, bad, rate and parseRetryAfter(res, 60) or nil end
	local data = decodeBody(res)
	if not data then return nil, "bad JSON" end
	if data.gameOver == true then return nil, tostring(data.result or "game over") end
	if type(data.bestMove) ~= "table" then return nil, "missing bestMove" end
	local uci = type(data.bestMove.uci) == "string" and data.bestMove.uci or nil
	if not uci or not string.match(uci, "^[a-h][1-8][a-h][1-8][qrbn]?$") then return nil, "bad UCI move" end
	local side = string.lower(tostring(data.sideToMove or ""))
	if side ~= "white" and side ~= "black" and side ~= "w" and side ~= "b" then
		side = string.match(fen, "^[^ ]+ ([wb]) ") or "w"
	end
	-- ChessVox returns scoreCp/mateIn from the side-to-move POV; the rest of this script uses White POV.
	local sign = (side == "black" or side == "b") and -1 or 1
	local cp = tonumber(data.scoreCp)
	if cp then cp = cp * sign end
	local mate = tonumber(data.mateIn)
	if mate then mate = mate * sign end
	local pvList = {}
	if type(data.pv) == "table" and type(data.pv.uci) == "table" then
		for _, u in ipairs(data.pv.uci) do
			if type(u) == "string" and string.match(u, "^[a-h][1-8][a-h][1-8][qrbn]?$") then
				pvList[#pvList + 1] = u
				if #pvList >= 12 then break end
			end
		end
	end
	return {
		uci = uci, cp = cp, mate = mate,
		depth = tonumber(data.depth) or depth,
		name = "ChessVox Stockfish 19 (chessvox.com)", reliability = 3.2,
		pv = pvList, alts = {}, credit = "https://chessvox.com",
	}
end

local function srcChessApi(fen, fast)
	local body = HttpService:JSONEncode({fen = fen, depth = fast and 12 or 18, variants = 1, maxThinkingTime = fast and 50 or 100})
	local res, herr = httpRequest({
		Url = "https://chess-api.com/v1", Method = "POST",
		Headers = {["Content-Type"] = "application/json"}, Body = body,
	}, fast and 4 or SF_TIMEOUT)
	if not res then return nil, herr end
	local bad, rate = statusProblem(res)
	if bad then return nil, bad, rate and parseRetryAfter(res, 30) or nil end
	local data = decodeBody(res)
	if not data then return nil, "bad JSON" end
	local item = data
	if data[1] ~= nil then
		item = nil
		for _, e in ipairs(data) do
			if type(e) == "table" and (e.move or e.lan) and (e.type == "bestmove" or not item) then item = e end
		end
	end
	if type(item) ~= "table" then return nil, "no result in response" end
	local mv = (type(item.move) == "string" and item.move) or (type(item.lan) == "string" and item.lan) or nil
	if not mv then return nil, tostring(item.text or "no move in response") end
	local uci = string.match(mv, "^([a-h][1-8][a-h][1-8][qrbn]?)$")
	if not uci then return nil, "bad move (" .. mv .. ")" end
	local cp = tonumber(item.centipawns)
	if not cp and tonumber(item.eval) then
		local e = tonumber(item.eval) * 100
		cp = (e >= 0) and math.floor(e + 0.5) or -math.floor(-e + 0.5)
	end
	local pvList
	if type(item.continuationArr) == "table" then
		pvList = {}
		for _, u in ipairs(item.continuationArr) do
			if type(u) == "string" and string.match(u, "^[a-h][1-8][a-h][1-8][qrbn]?$") then pvList[#pvList + 1] = u end
		end
	elseif type(item.continuation) == "string" then
		pvList = splitUci(item.continuation)
	end
	return {
		uci = uci, cp = cp, mate = tonumber(item.mate),
		depth = tonumber(item.depth) or 0,
		name = "chess-api.com (Stockfish)", reliability = 2,
		pv = pvList, alts = {},
	}
end

local function srcStockfishOnline(fen, fast)
	local depth = fast and 12 or SF_DEPTH
	local lastErr = "unknown"
	for attempt = 1, 2 do
		local res, herr = httpRequest({
			Url = "https://stockfish.online/api/s/v2.php?fen=" .. HttpService:UrlEncode(fen) .. "&depth=" .. tostring(depth),
			Method = "GET",
		}, fast and 4 or SF_TIMEOUT)
		if not res then return nil, herr end
		local bad, rate = statusProblem(res)
		if bad then return nil, bad, rate and parseRetryAfter(res, 30) or nil end
		local data = decodeBody(res)
		if not data then return nil, "bad JSON" end
		if data.success then
			local uci = type(data.bestmove) == "string" and string.match(data.bestmove, "bestmove%s+([a-h][1-8][a-h][1-8][qrbn]?)") or nil
			if not uci then return nil, "no bestmove" end
			local ev = tonumber(data.evaluation)
			return {
				uci = uci,
				cp = ev and math.floor(ev * 100 + (ev >= 0 and 0.5 or -0.5)) or nil,
				mate = tonumber(data.mate),
				depth = depth,
				name = "stockfish.online (Stockfish)", reliability = 1, assumed = true,
				pv = splitUci(type(data.continuation) == "string" and data.continuation or ""),
				alts = {},
			}
		end
		lastErr = tostring(data.data or data.error or data.message or "success=false")
		if attempt == 1 and depth > 12 and string.find(string.lower(lastErr), "depth", 1, true) then
			depth = 12
		else
			break
		end
	end
	return nil, lastErr
end

-- تحويل التقييم الموحد (منظور الأبيض) إلى قيمة رقمية من منظور صاحب الدور للمقارنة العادلة دون خلط Mate مع CP
local function normalizedSideScore(r, turn)
	local sign = (turn == "White") and 1 or -1
	if r.mate and r.mate ~= 0 then
		local m = r.mate * sign
		if m > 0 then
			return MATE - math.min(500, math.abs(m) * 10)
		else
			return -MATE + math.min(500, math.abs(m) * 10)
		end
	end
	if r.cp then
		return r.cp * sign
	end
	return 0
end

local function isMateResult(r)
	return r.mate ~= nil and r.mate ~= 0
end

local function selectBestCloudCandidate(validResults, turn)
	if #validResults == 0 then return nil, nil end
	local votes = {}
	for _, r in ipairs(validResults) do votes[r.uci] = (votes[r.uci] or 0) + 1 end

	-- تقييم centipawn يقيس الوضعية لا جودة اقتراح مختلف؛ نعتمد اتفاق المحركات أولاً،
	-- ثم عمق البحث المعلن، ثم موثوقية المصدر بدلاً من مقارنة أرقام غير متجانسة.
	table.sort(validResults, function(a, b)
		local va, vb = votes[a.uci] or 0, votes[b.uci] or 0
		if va ~= vb then return va > vb end
		local da, db = tonumber(a.depth) or 0, tonumber(b.depth) or 0
		if da ~= db then return da > db end
		return (a.reliability or 0) > (b.reliability or 0)
	end)

	local chosen = validResults[1]
	local distinct, summaryParts = {}, {}
	for _, r in ipairs(validResults) do
		distinct[r.uci] = true
		local evTxt = isMateResult(r) and ("M" .. tostring(r.mate)) or (r.cp and string.format("%+.2f", r.cp / 100) or "n/a")
		summaryParts[#summaryParts + 1] = string.format("%s: %s (%s, d%d)", r.shortLabel or r.name, r.uci, evTxt, r.depth or 0)
	end
	local countDistinct = 0
	for _ in pairs(distinct) do countDistinct += 1 end
	local diffNote = nil
	if countDistinct > 1 then
		diffNote = "تباين بين المحركات (اختيرت النقلة حسب اتفاق المصادر ثم عمق البحث والموثوقية): " .. table.concat(summaryParts, " | ")
	end
	return chosen, diffNote
end

local GRACE = 2.1
local TOTAL = 8.0
-- تبقى فترات التهدئة بعد إعادة تشغيل السكربت داخل نفس جلسة Roblox.
local cooldown = env.__CAEngineCooldowns or {}
env.__CAEngineCooldowns = cooldown
local sourceFailures = env.__CAEngineFailures or {}
env.__CAEngineFailures = sourceFailures

function queryEngines(fen, turn, isLegal, shouldStop, opts)
	local grace = (opts and opts.grace) or GRACE
	local total = (opts and opts.total) or TOTAL
	local fast = opts and opts.fast or false
	local sources = {
		{label = "Lichess Cloud", fn = srcLichess, state = "pending"},
		{label = "ChessVox", fn = srcChessVox, state = "pending"},
		{label = "chess-api", fn = srcChessApi, state = "pending"},
		{label = "stockfish.online", fn = srcStockfishOnline, state = "pending"},
	}
	local t00 = tick()
	for _, s0 in ipairs(sources) do
		local source = s0 -- capture this provider, not the mutable loop variable
		local fstate = sourceFailures[source.label]
		if type(fstate) ~= "table" then
			fstate = {streak = 0, inFlight = false}
			sourceFailures[source.label] = fstate
		end
		if cooldown[source.label] and t00 < cooldown[source.label] then
			source.state = "fail"
			source.err = string.format("cooldown %.0fs", cooldown[source.label] - t00)
		elseif source.label == "ChessVox" and type(env.__CAChessVoxLastRequest) == "number" and t00 - env.__CAChessVoxLastRequest < 3.05 then
			source.state = "fail"
			source.err = string.format("rate guard %.1fs", 3.05 - (t00 - env.__CAChessVoxLastRequest))
		elseif source.label == "Lichess Cloud" and type(env.__CALichessLastRequest) == "number" and t00 - env.__CALichessLastRequest < 1.05 then
			source.state = "fail"
			source.err = string.format("single-request guard %.1fs", 1.05 - (t00 - env.__CALichessLastRequest))
		elseif fstate.inFlight then
			source.state = "fail"
			source.err = "previous request still running"
		else
			if source.label == "ChessVox" then env.__CAChessVoxLastRequest = tick() end
			if source.label == "Lichess Cloud" then env.__CALichessLastRequest = tick() end
			fstate.inFlight = true
			task.spawn(function()
				local ok, r, err, cd = pcall(source.fn, fen, fast)
				fstate.inFlight = false
				if not ok then diag("source " .. source.label, r) end
				if cd and tonumber(cd) and cd > 0 then cooldown[source.label] = tick() + math.min(300, cd) end
				if ok and r then
					if isLegal(r.uci) then
						fstate.streak = 0
						r.shortLabel = source.label
						source.result = r
						source.state = "ok"
					else
						source.state = "fail"
						source.err = "illegal move " .. tostring(r.uci)
					end
				else
					local why = ok and tostring(err) or tostring(r)
					source.state = "fail"
					source.err = why
					local lowerWhy = string.lower(why)
					if not cd or not tonumber(cd) then
						if string.find(lowerWhy, "429", 1, true) or string.find(lowerWhy, "rate limit", 1, true) then
							cooldown[source.label] = tick() + 60
						elseif string.find(lowerWhy, "timeout", 1, true) or string.find(lowerWhy, "server error", 1, true)
							or string.find(lowerWhy, "network", 1, true) then
							fstate.streak = math.min(4, (tonumber(fstate.streak) or 0) + 1)
							local pause = math.min(24, 3 * (2 ^ (fstate.streak - 1)))
							cooldown[source.label] = tick() + pause
						end
					end
				end
			end)
		end
	end

	local t0 = tick()
	while true do
		task.wait(0.05)
		if shouldStop and shouldStop() then return nil, sources, "cancelled" end
		local elapsed = tick() - t0
		local anyPending = false
		local okList = {}
		for _, source in ipairs(sources) do
			if source.state == "pending" then
				anyPending = true
			elseif source.state == "ok" and source.result then
				okList[#okList + 1] = source.result
			end
		end
		if fast then
			if #okList > 0 and (elapsed >= grace or not anyPending) then
				local chosen, diffNote = selectBestCloudCandidate(okList, turn)
				return chosen, sources, nil, diffNote
			end
		elseif #okList > 0 then
			local votes, maxVotes = {}, 0
			for _, r in ipairs(okList) do
				votes[r.uci] = (votes[r.uci] or 0) + 1
				if votes[r.uci] > maxVotes then maxVotes = votes[r.uci] end
			end
			if maxVotes >= 2 and elapsed >= 0.75 then
				local chosen, diffNote = selectBestCloudCandidate(okList, turn)
				return chosen, sources, nil, diffNote
			end
			if #okList >= 2 and not anyPending then
				local chosen, diffNote = selectBestCloudCandidate(okList, turn)
				return chosen, sources, nil, diffNote
			end
			if #okList >= 2 and elapsed >= total * 0.72 then
				local chosen, diffNote = selectBestCloudCandidate(okList, turn)
				return chosen, sources, nil, diffNote
			end
		end
		if not anyPending or elapsed >= total then
			if #okList > 0 then
				local chosen, diffNote = selectBestCloudCandidate(okList, turn)
				return chosen, sources, nil, diffNote
			end
			return nil, sources
		end
	end
end

function summarizeSources(sources)
	local parts = {}
	for _, s in ipairs(sources) do
		local st = (s.state == "ok") and "OK" or (s.state == "pending" and "pending / لم يكتمل بعد" or tostring(s.err))
		parts[#parts + 1] = s.label .. ": " .. st
	end
	return table.concat(parts, " | ")
end
end

----------------------------------------------------------------------
-- الواجهة (مناسبة للمس على iPhone - ChessAssist Final)
----------------------------------------------------------------------
-- Keep the UI/runtime locals in their own lexical scope to stay below Luau's 200-local chunk limit.
do
local uiRefs = {}
local appState = {}
uiRefs.COL = {
	OK = Color3.fromRGB(125, 218, 183),
	BAD = Color3.fromRGB(232, 139, 145),
	WARN = Color3.fromRGB(224, 190, 125),
	NEUTRAL = Color3.fromRGB(202, 214, 220),
}
uiRefs.UI = {
	bg = Color3.fromRGB(18, 25, 31),
	panel = Color3.fromRGB(26, 36, 43),
	panel2 = Color3.fromRGB(32, 45, 53),
	stroke = Color3.fromRGB(62, 82, 91),
	text = Color3.fromRGB(228, 237, 239),
	muted = Color3.fromRGB(158, 178, 184),
	teal = Color3.fromRGB(54, 133, 118),
	blue = Color3.fromRGB(60, 108, 137),
	red = Color3.fromRGB(126, 70, 77),
	inactive = Color3.fromRGB(45, 59, 67),
	selected = Color3.fromRGB(55, 111, 103),
}

-- تفضيلات الواجهة والإعدادات تُحفظ في getgenv خلال جلسة التنفيذ، وتُستعاد عند إعادة تشغيل السكربت.
uiRefs.savedUI = env.__CAUIPrefs
if type(uiRefs.savedUI) ~= "table" then uiRefs.savedUI = {}; env.__CAUIPrefs = uiRefs.savedUI end
appState.isMinimized = uiRefs.savedUI.minimized == true
appState.autoScanEnabled = uiRefs.savedUI.autoScanEnabled ~= false
if type(env.__CAAutoScanEnabled) == "boolean" then appState.autoScanEnabled = env.__CAAutoScanEnabled end
appState.autoSide = env.__CAAutoSide or uiRefs.savedUI.autoSide or ((env.__CATurnMode == "White" or env.__CATurnMode == "Black") and env.__CATurnMode) or "Auto"
if appState.autoSide ~= "Auto" and appState.autoSide ~= "White" and appState.autoSide ~= "Black" then appState.autoSide = "Auto" end
appState.speedMode = (uiRefs.savedUI.speedMode == "fast") and "fast" or "deep"
appState.tableChoice = (type(uiRefs.savedUI.tableChoice) == "string" and uiRefs.savedUI.tableChoice ~= "") and uiRefs.savedUI.tableChoice or nil
appState.boardSource = uiRefs.savedUI.boardSource or env.__CABoardSource or "Physical"
if appState.boardSource ~= "Physical" and appState.boardSource ~= "ScreenUI" and appState.boardSource ~= "Auto" then appState.boardSource = "Physical" end
env.__CABoardSource = appState.boardSource
appState.castleOn = type(uiRefs.savedUI.castleOn) == "table" and {
	K = uiRefs.savedUI.castleOn.K == true, Q = uiRefs.savedUI.castleOn.Q == true,
	k = uiRefs.savedUI.castleOn.k == true, q = uiRefs.savedUI.castleOn.q == true,
} or {K = false, Q = false, k = false, q = false}
appState.castleTouched = uiRefs.savedUI.castleTouched == true
appState.epState = uiRefs.savedUI.epState
if appState.epState ~= "unset" and appState.epState ~= "none" and not (type(appState.epState) == "number" and appState.epState >= 1 and appState.epState <= 8 and appState.epState % 1 == 0) then
	appState.epState = "unset"
end
appState.selectedTab = (uiRefs.savedUI.selectedTab == "status" or uiRefs.savedUI.selectedTab == "settings") and uiRefs.savedUI.selectedTab or "actions"
local function saveUIPrefs()
	uiRefs.savedUI.autoScanEnabled = appState.autoScanEnabled
	uiRefs.savedUI.autoSide = appState.autoSide
	uiRefs.savedUI.speedMode = appState.speedMode
	uiRefs.savedUI.tableChoice = appState.tableChoice
	uiRefs.savedUI.boardSource = appState.boardSource
	env.__CABoardSource = appState.boardSource
	uiRefs.savedUI.castleOn = {K = appState.castleOn.K, Q = appState.castleOn.Q, k = appState.castleOn.k, q = appState.castleOn.q}
	uiRefs.savedUI.castleTouched = appState.castleTouched
	uiRefs.savedUI.epState = appState.epState
	uiRefs.savedUI.selectedTab = appState.selectedTab
	uiRefs.savedUI.minimized = appState.isMinimized
	env.__CAAutoScanEnabled = appState.autoScanEnabled
	env.__CAAutoSide = appState.autoSide
end

local guiParent = (gethui and gethui()) or player:WaitForChild("PlayerGui")
local oldGui = guiParent:FindFirstChild("ChessBestMoveGui")
if oldGui then oldGui:Destroy() end

local screenGui = Instance.new("ScreenGui")
screenGui.Name = "ChessBestMoveGui"
screenGui.ResetOnSpawn = false
screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
screenGui.Parent = guiParent

local frame = Instance.new("Frame")
frame.Name = "CompactChessAssist"
frame.Size = UDim2.fromOffset(360, 204)
frame.Position = UDim2.new(0.5, -180, 0, 8)
frame.BackgroundColor3 = uiRefs.UI.bg
frame.BorderSizePixel = 0
frame.ClipsDescendants = true
frame.Parent = screenGui
Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 12)
local frameStroke = Instance.new("UIStroke")
frameStroke.Color = uiRefs.UI.stroke
frameStroke.Transparency = 0.25
frameStroke.Thickness = 1
frameStroke.Parent = frame

local header = Instance.new("Frame")
header.Name = "Header"
header.Size = UDim2.new(1, 0, 0, 34)
header.BackgroundTransparency = 1
header.Parent = frame
local title = Instance.new("TextButton")
title.Size = UDim2.new(1, -72, 1, 0)
title.Position = UDim2.new(0, 9, 0, 0)
title.BackgroundTransparency = 1
title.AutoButtonColor = false
title.TextXAlignment = Enum.TextXAlignment.Left
title.TextColor3 = uiRefs.UI.text
title.Font = Enum.Font.GothamBold
title.TextSize = 13
title.Text = "ChessAssist  ·  تحليل"
title.Parent = header

local dragging, dragStart, startPos = false, nil, nil
myConns[#myConns + 1] = title.InputBegan:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseButton1 then
		dragging, dragStart, startPos = true, input.Position, frame.Position
		input.Changed:Connect(function()
			if input.UserInputState == Enum.UserInputState.End then
				dragging = false
				uiRefs.savedUI.position = frame.Position
			end
		end)
	end
end)
myConns[#myConns + 1] = UserInputService.InputChanged:Connect(function(input)
	if dragging and (input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseMovement) then
		local d = input.Position - dragStart
		frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
		uiRefs.savedUI.position = frame.Position
	end
end)

uiRefs.minBtn = Instance.new("TextButton")
uiRefs.minBtn.Size = UDim2.fromOffset(27, 25)
uiRefs.minBtn.Position = UDim2.new(1, -61, 0, 4)
uiRefs.minBtn.BackgroundColor3 = uiRefs.UI.inactive
uiRefs.minBtn.TextColor3 = uiRefs.UI.text
uiRefs.minBtn.Font = Enum.Font.GothamBold
uiRefs.minBtn.TextSize = 15
uiRefs.minBtn.Text = appState.isMinimized and "+" or "−"
uiRefs.minBtn.Parent = header
Instance.new("UICorner", uiRefs.minBtn).CornerRadius = UDim.new(0, 7)
uiRefs.closeBtn = Instance.new("TextButton")
uiRefs.closeBtn.Size = UDim2.fromOffset(27, 25)
uiRefs.closeBtn.Position = UDim2.new(1, -31, 0, 4)
uiRefs.closeBtn.BackgroundColor3 = uiRefs.UI.red
uiRefs.closeBtn.TextColor3 = uiRefs.UI.text
uiRefs.closeBtn.Font = Enum.Font.GothamBold
uiRefs.closeBtn.TextSize = 13
uiRefs.closeBtn.Text = "×"
uiRefs.closeBtn.Parent = header
Instance.new("UICorner", uiRefs.closeBtn).CornerRadius = UDim.new(0, 7)

uiRefs.minBtn.Text = appState.isMinimized and "+" or "−"
local miniSize = UDim2.fromOffset(164, 34)
local tabBar = Instance.new("Frame")
tabBar.Name = "Tabs"
tabBar.Size = UDim2.new(1, -14, 0, 27)
tabBar.Position = UDim2.new(0, 7, 0, 36)
tabBar.BackgroundTransparency = 1
tabBar.Parent = frame
local content = Instance.new("Frame")
content.Name = "Pages"
content.Size = UDim2.new(1, -14, 1, -72)
content.Position = UDim2.new(0, 7, 0, 66)
content.BackgroundTransparency = 1
content.Parent = frame

local function fitFrame()
	local cam = workspace.CurrentCamera
	local vp = cam and cam.ViewportSize
	if not vp or vp.X <= 0 or vp.Y <= 0 then return end
	local w = math.floor(math.min(540, math.max(284, vp.X - 16)))
	local h = math.floor(math.min(220, math.max(176, vp.Y * 0.24)))
	frame.Size = appState.isMinimized and miniSize or UDim2.fromOffset(w, h)
	local savedPos = uiRefs.savedUI.position
	local x, y
	if typeof(savedPos) == "UDim2" then
		x = savedPos.X.Scale * vp.X + savedPos.X.Offset
		y = savedPos.Y.Scale * vp.Y + savedPos.Y.Offset
	else
		x, y = (vp.X - w) / 2, 8
	end
	x = math.clamp(x, 0, math.max(0, vp.X - (appState.isMinimized and miniSize.X.Offset or w)))
	y = math.clamp(y, 0, math.max(0, vp.Y - (appState.isMinimized and miniSize.Y.Offset or h)))
	frame.Position = UDim2.fromOffset(math.floor(x), math.floor(y))
	if not appState.isMinimized then
		content.Size = UDim2.new(1, -14, 1, -72)
	end
end
local camera = workspace.CurrentCamera
if camera then
	local okViewport, viewportSignal = safe("viewport signal", function() return camera:GetPropertyChangedSignal("ViewportSize") end)
	if okViewport and viewportSignal then myConns[#myConns + 1] = viewportSignal:Connect(fitFrame) end
end

local order = 0
local function nextOrder() order += 1; return order end
local generation, busyGen = 0, nil
local cancelRun

local function addLabel(height, textSize, color, text, boxed)
	local l = Instance.new("TextLabel")
	l.Size = UDim2.new(1, 0, 0, height)
	l.LayoutOrder = nextOrder()
	l.BackgroundColor3 = uiRefs.UI.panel2
	l.BackgroundTransparency = boxed and 0 or 1
	l.TextColor3 = color
	l.Font = Enum.Font.Gotham
	l.TextSize = textSize
	l.TextWrapped = true
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.TextYAlignment = Enum.TextYAlignment.Top
	l.Text = text
	l.Parent = content
	if boxed then Instance.new("UICorner", l).CornerRadius = UDim.new(0, 7) end
	return l
end

local function addButton(parent, size, pos, bg, fg, text, order_)
	local b = Instance.new("TextButton")
	b.Size = size
	b.Position = pos or UDim2.new(0, 0, 0, 0)
	if order_ then b.LayoutOrder = order_ end
	b.BackgroundColor3 = bg
	b.TextColor3 = fg
	b.Font = Enum.Font.GothamSemibold
	b.TextSize = 11
	b.TextWrapped = true
	b.Text = text
	b.AutoButtonColor = true
	b.Parent = parent
	Instance.new("UICorner", b).CornerRadius = UDim.new(0, 7)
	return b
end
local function onTap(btn, fn)
	btn.Activated:Connect(function() fn() end)
end
local function addRow2(textA, textB, colorA, colorB)
	local row = Instance.new("Frame")
	row.Size = UDim2.new(1, 0, 0, 34)
	row.LayoutOrder = nextOrder()
	row.BackgroundTransparency = 1
	row.Parent = content
	local a = addButton(row, UDim2.new(0.49, 0, 1, 0), UDim2.new(0, 0, 0, 0), colorA, uiRefs.UI.text, textA)
	local b = addButton(row, UDim2.new(0.49, 0, 1, 0), UDim2.new(0.51, 0, 0, 0), colorB, uiRefs.UI.text, textB)
	return a, b
end

uiRefs.resultLabel = addLabel(60, 12, uiRefs.COL.NEUTRAL, "Waiting for Analysis\nاضغط «مسح وتحليل». ", true)
uiRefs.validLabel = addLabel(42, 10, uiRefs.COL.NEUTRAL, "", false)
uiRefs.connLabel = addLabel(42, 10, uiRefs.COL.NEUTRAL, "", false)
uiRefs.warnLabel = addLabel(42, 10, uiRefs.COL.WARN, "", false)
uiRefs.altLabel = addLabel(50, 10, uiRefs.COL.NEUTRAL, "", false)
for _, l in ipairs({uiRefs.resultLabel, uiRefs.validLabel, uiRefs.connLabel, uiRefs.warnLabel, uiRefs.altLabel}) do
	l.TextXAlignment = Enum.TextXAlignment.Right
end

uiRefs.analyzeBtn = addButton(content, UDim2.new(1, 0, 0, 34), nil, uiRefs.UI.teal, uiRefs.UI.text, "مسح وتحليل", nextOrder())
uiRefs.autoScanBtn = addButton(content, UDim2.new(1, 0, 0, 32), nil,
	appState.autoScanEnabled and uiRefs.UI.teal or uiRefs.UI.inactive, uiRefs.UI.text,
	appState.autoScanEnabled and "المسح التلقائي · يعمل" or "المسح التلقائي · متوقف", nextOrder())
uiRefs.speedBtn = addButton(content, UDim2.new(1, 0, 0, 32), nil, Color3.fromRGB(83, 87, 126), uiRefs.UI.text,
	(appState.speedMode == "fast") and "التحليل · سريع" or "التحليل · عميق", nextOrder())
uiRefs.stopBtn, uiRefs.refreshBtn = addRow2("إيقاف", "تحديث الرقعة", uiRefs.UI.red, uiRefs.UI.blue)
uiRefs.turnBtn = addButton(content, UDim2.new(1, 0, 0, 32), nil, uiRefs.UI.inactive, uiRefs.UI.text, "تحديد الدور: تلقائي", nextOrder())
uiRefs.autoSideBtn = addButton(content, UDim2.new(1, 0, 0, 32), nil, uiRefs.UI.inactive, uiRefs.UI.text,
	"جهة التحليل: " .. ((appState.autoSide == "Auto" and "كل الأدوار") or (appState.autoSide == "White" and "الأبيض فقط") or "الأسود فقط"), nextOrder())
uiRefs.tableBtn = addButton(content, UDim2.new(1, 0, 0, 32), nil, uiRefs.UI.inactive, uiRefs.UI.text,
	"الطاولة: " .. (appState.tableChoice or "تلقائي"), nextOrder())

uiRefs.castleTitleLabel = addLabel(22, 10, uiRefs.UI.muted, "التبييت: K / Q للأبيض · k / q للأسود", false)
uiRefs.castleRow = Instance.new("Frame")
uiRefs.castleRow.Size = UDim2.new(1, 0, 0, 32)
uiRefs.castleRow.LayoutOrder = nextOrder()
uiRefs.castleRow.BackgroundTransparency = 1
uiRefs.castleRow.Parent = content
uiRefs.castleBtns = {}
for i, key in ipairs({"K", "Q", "k", "q"}) do
	local trackedColor = (appState.castleTouched and appState.castleOn[key]) and uiRefs.UI.blue or uiRefs.UI.inactive
	local b = addButton(uiRefs.castleRow, UDim2.new(0.235, 0, 1, 0), UDim2.new((i - 1) * 0.255, 0, 0, 0),
		trackedColor, uiRefs.UI.text, key .. (appState.castleTouched and (appState.castleOn[key] and " · ON" or " · OFF") or " · تلقائي"))
	uiRefs.castleBtns[key] = b
end
uiRefs.epBtn = addButton(content, UDim2.new(1, 0, 0, 32), nil, uiRefs.UI.inactive, uiRefs.UI.text, "En passant: تلقائي", nextOrder())
uiRefs.resetRightsBtn = addButton(content, UDim2.new(1, 0, 0, 30), nil, uiRefs.UI.panel2, uiRefs.UI.text, "إعادة التبييت وEn passant للتلقائي", nextOrder())
uiRefs.flipBtn = addButton(content, UDim2.new(1, 0, 0, 32), nil, uiRefs.UI.panel2, uiRefs.UI.text, "قلب اتجاه الرقعة: تلقائي", nextOrder())
uiRefs.confirmBtn = addButton(content, UDim2.new(1, 0, 0, 32), nil, uiRefs.UI.panel2, uiRefs.UI.text, "تأكيد اتجاه الرقعة", nextOrder())
uiRefs.boardSourceBtn = addButton(content, UDim2.new(1, 0, 0, 32), nil, uiRefs.UI.selected, uiRefs.UI.text, "مصدر الرقعة: الطاولة ثلاثية الأبعاد", nextOrder())
uiRefs.pieceCalibrationBtn = addButton(content, UDim2.new(1, 0, 0, 32), nil, uiRefs.UI.inactive, uiRefs.UI.text,
	"تعلم صور القطع · متوقف", nextOrder())
uiRefs.copyFenBtn, uiRefs.copyBtn = addRow2("نسخ FEN", "نسخ التقرير", uiRefs.UI.blue, uiRefs.UI.blue)
uiRefs.boardTitleLabel = addLabel(20, 10, uiRefs.UI.muted, "اللوحة المقروءة · الأبيض أسفل", false)
uiRefs.boardLabel = addLabel(112, 12, uiRefs.UI.text, "", true)
uiRefs.boardLabel.Font = Enum.Font.Code

local tabButtons = {}
local function makeTab(key, label, orderIndex)
	local b = addButton(tabBar, UDim2.new(1 / 3, -4, 1, 0), UDim2.new((orderIndex - 1) / 3, orderIndex == 1 and 0 or 2, 0, 0),
		uiRefs.UI.inactive, uiRefs.UI.text, label)
	b.Name = "Tab_" .. key
	tabButtons[key] = b
	return b
end
makeTab("status", "الحالة", 1)
makeTab("actions", "التشغيل", 2)
makeTab("settings", "الإعدادات", 3)

uiRefs.makePanel = function(panelTitle, panelName)
	local panel = Instance.new("ScrollingFrame")
	panel.Name = "Page_" .. panelName
	panel.Size = UDim2.new(1, 0, 1, 0)
	panel.BackgroundColor3 = uiRefs.UI.panel
	panel.BorderSizePixel = 0
	panel.ScrollBarThickness = 2
	panel.ScrollBarImageColor3 = uiRefs.UI.muted
	panel.ScrollingDirection = Enum.ScrollingDirection.Y
	panel.AutomaticCanvasSize = Enum.AutomaticSize.Y
	panel.CanvasSize = UDim2.new(0, 0, 0, 0)
	panel.ElasticBehavior = Enum.ElasticBehavior.WhenScrollable
	panel.Visible = false
	panel.Parent = content
	Instance.new("UICorner", panel).CornerRadius = UDim.new(0, 8)
	local stroke = Instance.new("UIStroke")
	stroke.Color = uiRefs.UI.stroke
	stroke.Transparency = 0.55
	stroke.Thickness = 1
	stroke.Parent = panel
	local padding = Instance.new("UIPadding")
	padding.PaddingTop = UDim.new(0, 6)
	padding.PaddingBottom = UDim.new(0, 6)
	padding.PaddingLeft = UDim.new(0, 7)
	padding.PaddingRight = UDim.new(0, 7)
	padding.Parent = panel
	local list = Instance.new("UIListLayout")
	list.Padding = UDim.new(0, 4)
	list.SortOrder = Enum.SortOrder.LayoutOrder
	list.Parent = panel
	local head = Instance.new("TextLabel")
	head.Size = UDim2.new(1, -4, 0, 19)
	head.BackgroundTransparency = 1
	head.Text = panelTitle
	head.TextColor3 = Color3.fromRGB(178, 205, 194)
	head.Font = Enum.Font.GothamBold
	head.TextSize = 11
	head.TextXAlignment = Enum.TextXAlignment.Right
	head.LayoutOrder = 0
	head.Parent = panel
	return panel
end
uiRefs.statusPanel = uiRefs.makePanel("الحالة والنتيجة", "Status")
uiRefs.actionPanel = uiRefs.makePanel("التحكم والتحليل", "Actions")
uiRefs.positionPanel = uiRefs.makePanel("إعدادات الرقعة", "Settings")
uiRefs.moveItems = function(panel, items, heights)
	for i, obj in ipairs(items) do
		if obj then
			obj.Parent = panel
			obj.LayoutOrder = i
			obj.Position = UDim2.new(0, 0, 0, 0)
			obj.Size = UDim2.new(1, -4, 0, (heights and heights[obj]) or obj.Size.Y.Offset)
		end
	end
end
uiRefs.moveItems(uiRefs.statusPanel,
	{uiRefs.resultLabel, uiRefs.validLabel, uiRefs.connLabel, uiRefs.warnLabel, uiRefs.altLabel, uiRefs.boardTitleLabel, uiRefs.boardLabel},
	{[uiRefs.resultLabel] = 58, [uiRefs.validLabel] = 38, [uiRefs.connLabel] = 42, [uiRefs.warnLabel] = 40, [uiRefs.altLabel] = 48, [uiRefs.boardTitleLabel] = 19, [uiRefs.boardLabel] = 112})
uiRefs.stopRow = uiRefs.stopBtn.Parent
uiRefs.moveItems(uiRefs.actionPanel, {uiRefs.analyzeBtn, uiRefs.autoScanBtn, uiRefs.speedBtn, uiRefs.stopRow, uiRefs.turnBtn, uiRefs.autoSideBtn, uiRefs.tableBtn},
	{[uiRefs.analyzeBtn] = 33, [uiRefs.autoScanBtn] = 31, [uiRefs.speedBtn] = 31, [uiRefs.stopRow] = 33, [uiRefs.turnBtn] = 31, [uiRefs.autoSideBtn] = 31, [uiRefs.tableBtn] = 31})
uiRefs.copyRow = uiRefs.copyFenBtn.Parent
uiRefs.moveItems(uiRefs.positionPanel,
	{uiRefs.boardSourceBtn, uiRefs.pieceCalibrationBtn, uiRefs.castleTitleLabel, uiRefs.castleRow, uiRefs.epBtn, uiRefs.resetRightsBtn, uiRefs.flipBtn, uiRefs.confirmBtn, uiRefs.copyRow},
	{[uiRefs.boardSourceBtn] = 31, [uiRefs.pieceCalibrationBtn] = 31, [uiRefs.castleTitleLabel] = 20, [uiRefs.castleRow] = 31, [uiRefs.epBtn] = 31, [uiRefs.resetRightsBtn] = 29, [uiRefs.flipBtn] = 31, [uiRefs.confirmBtn] = 31, [uiRefs.copyRow] = 33})

local function selectTab(key, shouldSave)
	appState.selectedTab = (key == "actions" or key == "settings") and key or "status"
	uiRefs.statusPanel.Visible = appState.selectedTab == "status"
	uiRefs.actionPanel.Visible = appState.selectedTab == "actions"
	uiRefs.positionPanel.Visible = appState.selectedTab == "settings"
	for tabKey, btn in pairs(tabButtons) do
		btn.BackgroundColor3 = (tabKey == appState.selectedTab) and uiRefs.UI.selected or uiRefs.UI.inactive
		btn.TextColor3 = (tabKey == appState.selectedTab) and Color3.fromRGB(241, 248, 246) or uiRefs.UI.muted
	end
	if shouldSave ~= false then saveUIPrefs() end
end
for tabKey, btn in pairs(tabButtons) do
	local capturedKey = tabKey
	onTap(btn, function() selectTab(capturedKey, true) end)
end
selectTab(appState.selectedTab, false)

local function refreshBoardSourceButton()
	local labels = {Physical = "مصدر الرقعة: طاولة 3D", ScreenUI = "مصدر الرقعة: رقعة الواجهة", Auto = "مصدر الرقعة: تلقائي"}
	uiRefs.boardSourceBtn.Text = labels[appState.boardSource] or labels.Physical
	uiRefs.boardSourceBtn.BackgroundColor3 = appState.boardSource == "ScreenUI" and uiRefs.UI.blue or (appState.boardSource == "Auto" and uiRefs.UI.teal or uiRefs.UI.selected)
end
refreshBoardSourceButton()
local function refreshPieceCalibrationButton()
	local armed = env.__CAUIAllowOpeningCalibration == true
	uiRefs.pieceCalibrationBtn.Text = armed and "تعلم صور القطع · مسلح للوضع الابتدائي" or "تعلم صور القطع · متوقف"
	uiRefs.pieceCalibrationBtn.BackgroundColor3 = armed and uiRefs.UI.blue or uiRefs.UI.inactive
end
env.__CAUIPieceCalibrationRefresh = refreshPieceCalibrationButton
refreshPieceCalibrationButton()
onTap(uiRefs.pieceCalibrationBtn, function()
	-- Idempotent arm action: repeated taps must never turn calibration back off.
	-- Calibration disarms itself only after a verified 32-piece standard-start mapping.
	local wasArmed = env.__CAUIAllowOpeningCalibration == true
	env.__CAUIAllowOpeningCalibration = true
	refreshPieceCalibrationButton()
	uiRefs.connLabel.Text = wasArmed
		and "تعلم صور القطع مسلح بالفعل. لا تضغط الزر مرة أخرى؛ اضغط «مسح وتحليل»."
		or "تم تسليح تعلم صور القطع. اضغط «مسح وتحليل» مرة واحدة وانتظر نتيجة المعايرة."
	uiRefs.connLabel.TextColor3 = uiRefs.COL.NEUTRAL
end)
onTap(uiRefs.boardSourceBtn, function()
	cancelRun("تغيير مصدر الرقعة")
	if appState.boardSource == "Physical" then appState.boardSource = "ScreenUI"
	elseif appState.boardSource == "ScreenUI" then appState.boardSource = "Auto"
	else appState.boardSource = "Physical" end
	appState.tableChoice = nil
	uiBoard.cacheAt = 0
	refreshBoardSourceButton()
	saveUIPrefs()
	uiRefs.connLabel.Text = appState.boardSource == "ScreenUI" and "سيتم البحث داخل PlayerGui عن رقعة واجهة 8×8."
		or (appState.boardSource == "Auto" and "سيجرب الطاولة ثلاثية الأبعاد أولاً ثم رقعة الواجهة." or "تم اختيار الطاولة ثلاثية الأبعاد.")
	uiRefs.connLabel.TextColor3 = uiRefs.COL.NEUTRAL
end)

local function refreshCastleButtons() 
	for _, key in ipairs({"K", "Q", "k", "q"}) do
		local b = uiRefs.castleBtns[key]
		b.Text = key .. (appState.castleTouched and (appState.castleOn[key] and " · ON" or " · OFF") or " · تلقائي")
		b.BackgroundColor3 = (appState.castleTouched and appState.castleOn[key]) and uiRefs.UI.blue or uiRefs.UI.inactive
	end
end
for _, key in ipairs({"K", "Q", "k", "q"}) do
	local capturedKey = key
	onTap(uiRefs.castleBtns[key], function()
		cancelRun()
		appState.castleTouched = true
		appState.castleOn[capturedKey] = not appState.castleOn[capturedKey]
		refreshCastleButtons()
		saveUIPrefs()
	end)
end

local function refreshEpButton()
	if appState.epState == "unset" then
		uiRefs.epBtn.Text = "En passant · تلقائي"
		uiRefs.epBtn.BackgroundColor3 = uiRefs.UI.inactive
	elseif appState.epState == "none" then
		uiRefs.epBtn.Text = "En passant · لا يوجد يدوياً"
		uiRefs.epBtn.BackgroundColor3 = uiRefs.UI.panel2
	else
		uiRefs.epBtn.Text = "En passant · " .. FILES[appState.epState] .. " يدوياً"
		uiRefs.epBtn.BackgroundColor3 = uiRefs.UI.blue
	end
end
refreshCastleButtons()
refreshEpButton()
tabBar.Visible = not appState.isMinimized
content.Visible = not appState.isMinimized
fitFrame()
saveUIPrefs()

onTap(uiRefs.resetRightsBtn, function()
	cancelRun()
	appState.castleTouched = false
	appState.castleOn = {K = false, Q = false, k = false, q = false}
	appState.epState = "unset"
	refreshCastleButtons()
	refreshEpButton()
	saveUIPrefs()
end)

onTap(uiRefs.epBtn, function()
	cancelRun()
	if appState.epState == "unset" then appState.epState = "none"
	elseif appState.epState == "none" then appState.epState = 1
	elseif type(appState.epState) == "number" and appState.epState < 8 then appState.epState += 1
	else appState.epState = "unset" end
	refreshEpButton()
	saveUIPrefs()
end)

onTap(uiRefs.minBtn, function()
	appState.isMinimized = not appState.isMinimized
	uiRefs.savedUI.minimized = appState.isMinimized
	uiRefs.minBtn.Text = appState.isMinimized and "+" or "−"
	tabBar.Visible = not appState.isMinimized
	content.Visible = not appState.isMinimized
	fitFrame()
	saveUIPrefs()
end)

local alive = true
local function setResult(text, color) if not alive then return end; uiRefs.resultLabel.Text = text; uiRefs.resultLabel.TextColor3 = color or uiRefs.COL.NEUTRAL end
local function setValid(text, color) if not alive then return end; uiRefs.validLabel.Text = text; uiRefs.validLabel.TextColor3 = color or uiRefs.COL.NEUTRAL end
local function setConn(text, color) if not alive then return end; uiRefs.connLabel.Text = text; uiRefs.connLabel.TextColor3 = color or uiRefs.COL.NEUTRAL end
local function setWarn(text) if not alive then return end; uiRefs.warnLabel.Text = text end
local function setAlt(text) if not alive then return end; uiRefs.altLabel.Text = text end

cancelRun = function(msg)
	generation += 1
	uiBoard.clearArrow()
	busyGen = nil
	if not alive then return end
	safe("clear hints", function() highlightFolder:ClearAllChildren() end)
	setWarn("")
	setAlt("")
	setResult("Waiting for Analysis\n" .. (msg or "المدخلات تغيّرت — اضغط «مسح وتحليل» لإعادة التحليل."), uiRefs.COL.NEUTRAL)
end

local function shutdown()
	if not alive then return end
	saveUIPrefs()
	alive = false
	generation += 1; busyGen = nil
	for _, c in ipairs(myConns) do safe("disconnect", function() c:Disconnect() end) end
	uiBoard.clearArrow()
	if env.__CAUIPieceCalibrationRefresh == refreshPieceCalibrationButton then env.__CAUIPieceCalibrationRefresh = nil end
	safe("destroy hints", function() highlightFolder:Destroy() end)
	safe("destroy gui", function() screenGui:Destroy() end)
end
env.__ChessAssistShutdown = shutdown
onTap(uiRefs.closeBtn, shutdown)


----------------------------------------------------------------------
-- التحليل والعرض
----------------------------------------------------------------------
local turnMode = env.__CATurnMode or uiRefs.savedUI.turnMode or "Auto"
env.__CALastObservedTurn = nil
local lastReportText = ""
local cache = {fen = nil, uci = nil, res = nil}
local failCache = {fen = nil, t = 0, err = nil}

local function moveText(m)
	local t = sqName(m.r1, m.c1) .. sqName(m.r2, m.c2)
	if m.promo then t = t .. PROMO_LETTER[m.promo] end
	return t
end

local function evalDisplay(r)
	if r.mate then
		if r.mate == 0 then return "n/a" end
		return string.format("Mate in %d (%s mates)", math.abs(r.mate), r.mate > 0 and "White" or "Black")
	end
	if r.cp then
		return string.format("%+.2f (White's view%s)", r.cp / 100, r.assumed and ", assumed" or "")
	end
	return "n/a"
end

local function boardChanged(tbl, sig0)
	local nb = uiBoard.fullBoardScan(tbl)
	return (not nb) or boardSig(nb) ~= sig0
end

local ARABIC_PIECE = {Pawn = "بيدق", Knight = "حصان", Bishop = "فيل", Rook = "رخ", Queen = "وزير", King = "ملك"}
local lastFen = ""

local function evalShort(r)
	if r.mate and r.mate ~= 0 then return (r.mate > 0 and "M+" or "M-") .. tostring(math.abs(r.mate)) end
	if r.cp then return string.format("%+.2f", r.cp / 100) end
	return "?"
end

local function evalMeaning(r)
	if r.mate and r.mate ~= 0 then
		return string.format("مات إجباري خلال %d نقلة لصالح %s", math.abs(r.mate), r.mate > 0 and "الأبيض" or "الأسود")
	end
	if not r.cp then return nil end
	local a = math.abs(r.cp)
	local who = (r.cp > 0) and "الأبيض" or "الأسود"
	if a < 30 then return "الوضع متوازن تقريباً" end
	if a < 120 then return "أفضلية طفيفة لـ" .. who end
	if a < 300 then return "أفضلية واضحة لـ" .. who end
	return "أفضلية كبيرة لـ" .. who
end

local function explainMove(eb, st, turn, m, result)
	local parts = {}
	local target = eb[m.r2][m.c2]
	if m.isCastle then parts[#parts + 1] = "تبييت (أمان الملك وتفعيل الرخ)"
	elseif m.isEP then parts[#parts + 1] = "أخذ بالمرور"
	elseif target then parts[#parts + 1] = "يأخذ " .. ARABIC_PIECE[target.type] end
	if m.promo then parts[#parts + 1] = "ترقية إلى " .. ARABIC_PIECE[m.promo] end
	local b2, s2 = copyBoard(eb), copyState(st)
	makeMove(b2, s2, m)
	local enemy = OPP[turn]
	local givesCheck = isAttacked(b2, s2.kr[enemy], s2.kc[enemy], turn)
	local replies = #legalMoves(b2, s2, enemy)
	if givesCheck and replies == 0 then parts[#parts + 1] = "كش مات"
	elseif givesCheck then parts[#parts + 1] = "يعطي كش"
	elseif replies == 0 then parts[#parts + 1] = "تحذير: تعادل (Stalemate)" end
	if replies > 0 and see(b2, m.r2, m.c2, enemy) > 0 then parts[#parts + 1] = "تنبيه: القطعة المتحركة قد تُؤخذ بعدها" end
	if #parts == 0 then parts[#parts + 1] = "نقلة هادئة تحسّن الوضعية" end
	local meaning = evalMeaning(result)
	return table.concat(parts, "، ") .. (meaning and ("\n" .. meaning) or "")
end

local function validatePV(board, st, color, list, bestUci)
	if type(list) ~= "table" or #list == 0 then return nil end
	local function tryList(l)
		local b, s2 = copyBoard(board), copyState(st)
		local side, out = color, {}
		for i, u in ipairs(l) do
			if i > 10 then break end
			local m = findLegal(b, s2, side, uciToMove(u))
			if not m then break end
			out[#out + 1] = u
			makeMove(b, s2, m)
			side = OPP[side]
		end
		return out
	end
	local seq = (list[1] == bestUci) and list or {bestUci, table.unpack(list)}
	local out = tryList(seq)
	return (#out >= 2) and out or nil
end

local function localResult(sc, depth, turn, nodes)
	local r = {kind = "localeng", name = "Local Engine (not Stockfish)", depth = depth, nodes = nodes}
	if math.abs(sc) > MATE - 100 then
		local n = math.ceil((MATE - math.abs(sc)) / 2)
		local whiteMates = ((sc > 0) == (turn == "White"))
		r.mate = whiteMates and n or -n
	else
		r.cp = (turn == "White") and sc or -sc
	end
	return r
end

local function fail(msg)
	setResult("No Reliable Move\n" .. msg, uiRefs.COL.BAD)
end

local function pieceLists(board)
	local order = {King = 1, Queen = 2, Rook = 3, Bishop = 4, Knight = 5, Pawn = 6}
	local out = {White = {}, Black = {}}
	for r = 1, 8 do
		for c = 1, 8 do
			local p = board[r][c]
			if p then
				local list = out[p.color]
				list[#list + 1] = {order[p.type], PIECE_CHAR[p.type] .. sqName(r, c)}
			end
		end
	end
	local function join(list)
		table.sort(list, function(a, b) if a[1] ~= b[1] then return a[1] < b[1] end return a[2] < b[2] end)
		local t = {}
		for _, e in ipairs(list) do t[#t + 1] = e[2] end
		return table.concat(t, " ")
	end
	return join(out.White), join(out.Black), #out.White, #out.Black
end

local KIND_TITLE = {
	external = "STOCKFISH (external)",
	localeng = "LOCAL ENGINE - not Stockfish",
	book = "OPENING BOOK - اقتراح افتتاحية وليس نتيجة بحث محرك",
	forced = "ONLY LEGAL MOVE",
}

local function appendUniqueWarn(existing, msg)
	if not msg or msg == "" then return existing end
	if existing == "" then return msg end
	if string.find(existing, msg, 1, true) then return existing end
	return existing .. "\n" .. msg
end

local function doAnalysis(myGen, scanOnly, autoTriggered)
	local function stale() return (not alive) or myGen ~= generation end
	local tStart = tick()

	local tbl, tnote, tcount = findActiveChessTable(appState.tableChoice)
	if not tbl then
		local sourceReason
		if appState.boardSource == "ScreenUI" then
			sourceReason = "Source=ScreenUI\n" .. uiBoard.report .. " | لم يتم العثور على شبكة واجهة مؤكدة."
		elseif appState.boardSource == "Auto" then
			sourceReason = "Source=Auto\nPhysical: " .. tostring(lastPhysicalDiscoveryReport)
				.. "\nScreenUI: " .. tostring(uiBoard.report)
		else
			sourceReason = "Source=Physical\n" .. tostring(lastPhysicalDiscoveryReport)
		end
		lastReportText = sourceReason .. "\nلم يتم العثور على بنية رقعة متوافقة؛ لم تُرسل وضعية تخمينية للمحركات."
		fail("لم أجد رقعة متوافقة مع مصدر القراءة المحدد. " .. sourceReason .. " | لم تُرسل وضعية تخمينية للمحركات.")
		return
	end
	local board, grid, serr, sig0 = stableScan(tbl)
	if stale() then return end
	if not board then
		lastReportText = (serr or "تعذّر مسح الرقعة") .. "\n" .. lastDiscoveryReport
		fail((serr or "تعذّر مسح الرقعة") .. " | " .. lastDiscoveryReport)
		return
	end
	uiRefs.boardLabel.Text = asciiBoard(board)
	local wList, bList, wN, bN = pieceLists(board)
	local rec = grid.orientRec
	local function reportHead(extra)
		return {
			"=== " .. VERSION_TAG .. " ===",
			extra,
			"Table: " .. tbl.Name .. " (" .. tostring(tnote) .. (tcount and (", " .. tostring(tcount) .. " valid tables") or "") .. ")",
			(type(tbl) == "table" and tbl.__caUIBoard) and ("Board Source: Screen UI | ScreenGui=" .. tbl.screenGui.Name .. " | grid cells=" .. tostring(tbl.foundCells) .. " | checker=" .. tostring(tbl.checker)) or "Board Source: Physical 3D",
			"Orientation: " .. rec.how .. " | confirmed=" .. tostring(rec.confirmed)
				.. " | flipRows=" .. tostring(grid.flipRows) .. " flipCols=" .. tostring(grid.flipCols),
			"Pieces: White " .. tostring(wN) .. " | Black " .. tostring(bN) .. " | flagged dead " .. tostring(grid.deadCount)
				.. " | visible but off-board " .. tostring(grid.offBoard) .. " | collisions " .. tostring(grid.collisions),
			"Collision details: " .. ((grid.collisionDetails and #grid.collisionDetails > 0) and table.concat(grid.collisionDetails, " ; ") or "none"),
			"Unknown on-board objects: " .. ((grid.unknownOnBoard and #grid.unknownOnBoard > 0) and table.concat(grid.unknownOnBoard, ", ") or "none"),
			"White: " .. wList,
			"Black: " .. bList,
		}
	end

	if grid.collisions > 0 then
		setValid("Invalid Position: قطعتان على نفس الخانة (" .. tostring(grid.collisions) .. ")", uiRefs.COL.BAD)
		fail("قراءة غير موثوقة — لن أرسلها للمحرك.")
		lastReportText = table.concat(reportHead("Invalid Position: duplicate pieces on one square"), "\n") .. "\n" .. asciiBoard(board)
		return
	end
	if #grid.unknownOnBoard > 0 then
		local names = table.concat(grid.unknownOnBoard, ", ", 1, math.min(3, #grid.unknownOnBoard))
		setValid("Invalid Position: كائن غير معروف فوق الرقعة (" .. names .. ")", uiRefs.COL.BAD)
		fail("قد تكون قطعة لا أعرف نوعها — أرسل لي اسمها لأضيفه. لن أحلل وضعية غير مكتملة.")
		lastReportText = table.concat(reportHead("Invalid Position: unknown objects on board: " .. names), "\n") .. "\n" .. asciiBoard(board)
		return
	end
	local scanNote = (grid.offBoard > 0) and (tostring(grid.offBoard) .. " قطعة/مجسم خارج الرقعة وتم تجاهله في قراءة الخانات (قد يكون من عرض القطع المأكولة)") or nil

	if not rec.confirmed then
		setValid("Orientation Unconfirmed", uiRefs.COL.WARN)
		setResult("No Reliable Move\nقارن اللوحة النصية أدناه برقعتك (الأبيض أسفل، a على اليسار). إن لم تطابق اضغط «قلب الاتجاه»، وعندما تطابق اضغط «تأكيد اتجاه الرقعة».", uiRefs.COL.WARN)
		lastReportText = table.concat(reportHead("Orientation unconfirmed — no analysis"), "\n") .. "\n" .. asciiBoard(board)
		return
	end

	local atStart = isStartPosition(board)
	local tracked = updateHistoryTracker(tableStableKey(tbl), board, sig0)

	-- حقوق التبييت: يدوي > سجل تاريخي متتبع > مستحيل من مواقع القطع > UNKNOWN
	local castle, castleSrc, castleUnknown, castlePossStr
	if appState.castleTouched then
		castle, castleSrc = appState.castleOn, "manual"
	elseif tracked and tracked.castleKnown then
		castle = tracked.castle
		castleSrc = (tracked.movesCount == 0) and "start position (tracked)" or ("tracked history (" .. tostring(tracked.movesCount) .. " ply)")
	else
		local poss = possibleCastle(board)
		local letters = (poss.K and "K" or "") .. (poss.Q and "Q" or "") .. (poss.k and "k" or "") .. (poss.q and "q" or "")
		castle = {K = false, Q = false, k = false, q = false}
		if letters ~= "" then
			castleUnknown, castleSrc, castlePossStr = true, "UNKNOWN (no move history; assumed - in FEN)", letters
		else
			castleSrc = "none (impossible by piece placement)"
		end
	end
	local castleCorrectionNote
	local physicallyPossibleCastle = possibleCastle(board)
	for _, key in ipairs({"K", "Q", "k", "q"}) do
		if castle[key] and not physicallyPossibleCastle[key] then
			castle[key] = false
			if appState.castleTouched then
				appState.castleOn[key] = false
				local btn = uiRefs.castleBtns[key]
				if btn then
					btn.Text = key .. ": OFF"
					btn.BackgroundColor3 = Color3.fromRGB(55, 55, 68)
				end
			end
			castleCorrectionNote = "تم تجاهل حق تبييت غير ممكن حالياً (" .. key .. ")؛ الملك أو الرخ ليس في مربع البداية"
		end
	end
	if castleCorrectionNote then
		castleSrc = castleSrc .. " (impossible rights cleared)"
		if appState.castleTouched then
			refreshCastleButtons()
			saveUIPrefs()
		end
	end
	local castleStr = (castle.K and "K" or "") .. (castle.Q and "Q" or "") .. (castle.k and "k" or "") .. (castle.q and "q" or "")
	if castleStr == "" then castleStr = "-" end

	local okv, reason = validatePosition(board, castle)
	if not okv then
		setValid("Invalid Position: " .. reason, uiRefs.COL.BAD)
		fail("وضعية غير صحيحة — لن أرسلها للمحرك.")
		lastReportText = table.concat(reportHead("Invalid Position: " .. reason), "\n") .. "\n" .. asciiBoard(board)
		return
	end

	-- الدور
	local turn, turnSrc
	if autoTriggered and tracked and tracked.nextTurn then
		turn, turnSrc = tracked.nextTurn, "Tracked history (automatic)"
	elseif autoTriggered and env.__CALastObservedTurn and tick() - env.__CALastObservedTurn.at <= 2.2 then
		turn, turnSrc = env.__CALastObservedTurn.side, "Recent active clock (automatic)"
	elseif not autoTriggered and (turnMode == "White" or turnMode == "Black") then
		turn, turnSrc = turnMode, "Manual"
	elseif atStart then
		turn, turnSrc = "White", "Start position"
	else
		setValid("Detecting turn from clock...", uiRefs.COL.NEUTRAL)
		local t, why = detectTurnFromClock(tbl)
		if stale() then return end
		if not t then
			if tracked and tracked.nextTurn then
				turn, turnSrc = tracked.nextTurn, "Tracked history"
			else
				setValid("Turn Unknown", uiRefs.COL.WARN)
				fail("الدور غير معروف (" .. tostring(why) .. ").\nاختر الدور يدوياً من زر «الدور».")
				lastReportText = table.concat(reportHead("Turn unknown — no analysis"), "\n") .. "\n" .. asciiBoard(board)
				return
			end
		else
			turn, turnSrc = t, "Clock"
		end
	end
	local enemy = OPP[turn]

	local eb = copyBoard(board)
	local st = buildState(eb, castle)
	local turnCorrectionNote
	local function opponentKingIsInCheck(candidateTurn)
		local candidateEnemy = OPP[candidateTurn]
		return isAttacked(eb, st.kr[candidateEnemy], st.kc[candidateEnemy], candidateTurn)
	end
	if opponentKingIsInCheck(turn) then
		local alternateTurn = OPP[turn]
		if (autoTriggered or turnMode == "Auto") and not opponentKingIsInCheck(alternateTurn) then
			local oldTurn = turn
			turn = alternateTurn
			enemy = OPP[turn]
			turnSrc = turnSrc .. " (auto-corrected by legal position)"
			turnCorrectionNote = "تم تصحيح الدور تلقائياً من " .. oldTurn .. " إلى " .. turn .. " لأن قراءة الساعة/السجل جعلت ملك الخصم في كش وهو ليس دوره"
		else
			setValid("Invalid Position: ملك " .. enemy .. " في كش وليس دوره (تحقق من الدور)", uiRefs.COL.BAD)
			fail("وضعية غير صحيحة — الدور الحالي لا يطابق قواعد الشطرنج. تحقق من الدور أو من قراءة الرقعة.")
			lastReportText = table.concat(reportHead("Invalid Position: side not to move is in check"), "\n") .. "\n" .. asciiBoard(board)
			return
		end
	end

	-- En passant: يدوي > سجل تاريخي متتبع > مستحيل من مواقع البيادق > UNKNOWN
	local epFiles = possibleEP(eb, turn)
	local epStr, epSrc, epUnknown = "-", nil, false
	local epManualWarning
	if appState.epState == "none" then
		epSrc = "manual: none"
	elseif type(appState.epState) == "number" then
		local okEp = false
		for _, f in ipairs(epFiles) do
			if f == appState.epState then okEp = true end
		end
		if not okEp then
			epManualWarning = "تم تجاهل اختيار En passant اليدوي (" .. FILES[appState.epState] .. ") لأنه لا يطابق الرقعة الحالية"
			appState.epState = "unset"
			uiRefs.epBtn.Text = "En passant · تلقائي"
			uiRefs.epBtn.BackgroundColor3 = uiRefs.UI.inactive
			saveUIPrefs()
			if tracked and tracked.epKnown and tracked.nextTurn == turn then
				if tracked.ep then
					st.ep = {r = tracked.ep.r, c = tracked.ep.c}
					epStr = sqName(st.ep.r, st.ep.c)
					epSrc = "tracked history (manual override ignored)"
				else
					epSrc = "none (tracked history; manual override ignored)"
				end
			elseif #epFiles > 0 then
				epUnknown = true
				local fl = {}
				for _, f in ipairs(epFiles) do fl[#fl + 1] = FILES[f] end
				epSrc = "UNKNOWN (manual setting ignored; possible on: " .. table.concat(fl, ",") .. ")"
			else
				epSrc = "none (manual setting ignored; impossible by piece placement)"
			end
		else
			st.ep = {r = (turn == "White") and 6 or 3, c = appState.epState}
			epStr = FILES[appState.epState] .. tostring(st.ep.r)
			epSrc = "manual"
		end
	elseif tracked and tracked.epKnown and tracked.nextTurn == turn then
		if tracked.ep then
			st.ep = {r = tracked.ep.r, c = tracked.ep.c}
			epStr = sqName(st.ep.r, st.ep.c)
			epSrc = "tracked history (verified 2-step pawn advance)"
		else
			epSrc = "none (tracked history)"
		end
	elseif #epFiles == 0 then
		epSrc = "none (impossible by piece placement)"
	else
		epUnknown = true
		local fl = {}
		for _, f in ipairs(epFiles) do fl[#fl + 1] = FILES[f] end
		epSrc = "UNKNOWN (no move history; possible on: " .. table.concat(fl, ",") .. ")"
	end

	setValid("Position Valid | Turn: " .. turn .. " (" .. turnSrc .. ") | Castling: " .. castleStr
		.. " [" .. castleSrc .. "] | EP: " .. epStr, uiRefs.COL.OK)

	local tableWarn
	if tnote == "nearest" and tcount > 1 then
		tableWarn = "عدة طاولات (" .. tostring(tcount) .. ") — استخدمت الأقرب: " .. tbl.Name .. "؛ اخترها يدوياً إن لم تكن طاولتك"
	end
	local limitedParts = {}
	if castleUnknown then limitedParts[#limitedParts + 1] = "التبييت UNKNOWN (قد يكون ممكناً: " .. castlePossStr .. " — أُرسل -)" end
	if epUnknown then limitedParts[#limitedParts + 1] = "En passant UNKNOWN (قد يكون ممكناً — أُرسل -)" end
	local limited = #limitedParts > 0
	local warnParts = {}
	if turnCorrectionNote then warnParts[#warnParts + 1] = "[تنبيه الدور] " .. turnCorrectionNote end
	if castleCorrectionNote then warnParts[#warnParts + 1] = "[تنبيه التبييت] " .. castleCorrectionNote end
	if epManualWarning then warnParts[#warnParts + 1] = "[تنبيه En passant] " .. epManualWarning end
	for _, p in ipairs(limitedParts) do warnParts[#warnParts + 1] = p end
	if scanNote then warnParts[#warnParts + 1] = scanNote end
	if tableWarn then warnParts[#warnParts + 1] = tableWarn end
	local warnText = ""
	if #warnParts > 0 then
		warnText = (limited and "[!] LIMITED ANALYSIS: " or "[!] ") .. table.concat(warnParts, " | ")
	end
	setWarn(warnText)

	if insufficientMaterial(board) then
		setResult("Draw\nتعادل: مادة غير كافية للمات.", uiRefs.COL.WARN)
		lastReportText = table.concat(reportHead("Draw: insufficient material"), "\n") .. "\n" .. asciiBoard(board)
		return
	end

	local legal = legalMoves(eb, st, turn)
	if #legal == 0 then
		local inCheck = isAttacked(eb, st.kr[turn], st.kc[turn], enemy)
		setResult(inCheck and ("Checkmate\n" .. turn .. " ممات — لا نقلات قانونية.") or ("Stalemate\nتعادل (Stalemate) — لا نقلات قانونية."), uiRefs.COL.WARN)
		lastReportText = table.concat(reportHead(inCheck and "Checkmate" or "Stalemate"), "\n") .. "\n" .. asciiBoard(board)
		return
	end

	local countersKnown = tracked and tracked.nextTurn == turn
	local halfmoveClock = countersKnown and tracked.halfmoveClock or 0
	local fullmoveNumber = countersKnown and tracked.fullmoveNumber or 1
	local fen, shortFen = boardToFEN(eb, turn, st, halfmoveClock, fullmoveNumber)
	local okf, whyf = validateFEN(fen, eb, turn)
	if not okf then
		setValid("Invalid FEN: " .. whyf, uiRefs.COL.BAD)
		fail("لن أرسل FEN غير صحيح للمحركات.")
		lastReportText = table.concat(reportHead("Invalid FEN: " .. whyf), "\n") .. "\nFEN: " .. fen .. "\n" .. asciiBoard(board)
		return
	end
	local threats = scanThreats(eb, turn)
	local best, result, connStr, sfErr

	local function finishReport(resultLine, evalLine)
		local lines = reportHead(resultLine)
		lines[#lines + 1] = evalLine or ""
		lines[#lines + 1] = "Position Valid | Turn: " .. turn .. " (" .. turnSrc .. ")"
		lines[#lines + 1] = "Castling: " .. castleStr .. " [" .. castleSrc .. "]"
		lines[#lines + 1] = "En passant: " .. epStr .. " [" .. epSrc .. "]"
		lines[#lines + 1] = countersKnown
			and ("Halfmove/Fullmove: " .. tostring(halfmoveClock) .. " " .. tostring(fullmoveNumber) .. " (tracked from observed game history)")
			or "Halfmove/Fullmove: UNKNOWN (0 1 placeholders; game history was not fully observed)"
		lines[#lines + 1] = "FEN sent: " .. fen
		lines[#lines + 1] = "Connection: " .. tostring(connStr)
		lines[#lines + 1] = (warnText ~= "") and warnText or "No limitations flagged"
		lines[#lines + 1] = "Threats on side to move: " .. ((#threats > 0) and table.concat(threats, ", ") or "none")
		lines[#lines + 1] = asciiBoard(board)
		if #diagLog > 0 then
			lines[#lines + 1] = "Diagnostics (caught errors):"
			for _, d in ipairs(diagLog) do lines[#lines + 1] = "  " .. d end
		end
		lastReportText = table.concat(lines, "\n")
	end

	lastFen = fen
	if scanOnly then
		setResult("Position Refreshed\nتم تحديث قراءة الوضعية (بدون تحليل). اضغط «مسح وتحليل» للتحليل.", uiRefs.COL.NEUTRAL)
		connStr = "Refresh only — no engine contacted"
		finishReport("Position refreshed (no analysis)")
		return
	end
	if #legal == 1 then
		best, result, connStr = legal[1], {kind = "forced", name = "Rules (only legal move)"}, "No network needed"
	elseif cache.fen == fen and cache.uci then
		local m = findLegal(eb, st, turn, uciToMove(cache.uci))
		if m then
			best = m
			result = {}
			for k, v in pairs(cache.res) do result[k] = v end
			result.cached = true
			connStr = "Cached — no new request"
		end
	end

	local skipNetwork = false
	if not best and failCache.fen == fen and tick() - failCache.t < 8 then
		skipNetwork = true
		sfErr, connStr = failCache.err, "Recent failure reused (no new request for 8s)"
	end

	local localWorkerDone, localWorkerCancel, localPack, localWorkerError = false, false, nil, nil
	local localBudget = (appState.speedMode == "fast") and LOCAL_FAST_TIME or LOCAL_TIME
	local function startLocalWorker()
		if localWorkerDone or localPack then return end
		local lbBoard, lbSt = copyBoard(eb), copyState(st)
		task.spawn(function()
			while env.__CALocalSearchBusy and not localWorkerCancel and not stale() do task.wait(0.03) end
			if localWorkerCancel or stale() then localWorkerDone = true; return end
			local searchToken = {}
			env.__CALocalSearchBusy = true
			env.__CALocalSearchOwner = searchToken
			local okSearch, lb, lsc, ld, lnodes, rootScores = pcall(searchBest, lbBoard, lbSt, turn, localBudget, LOCAL_MAX_DEPTH, true,
				function() return localWorkerCancel or stale() end)
			if env.__CALocalSearchOwner == searchToken then
				env.__CALocalSearchOwner = nil
				env.__CALocalSearchBusy = false
			end
			if okSearch and not stale() and not localWorkerCancel then
				localPack = {move = lb, score = lsc, depth = ld, nodes = lnodes, rootScores = rootScores, board = lbBoard, state = lbSt}
			elseif not okSearch then
				localWorkerError = tostring(lb)
				diag("local engine", lb)
			end
			localWorkerDone = true
		end)
	end

	if not best then startLocalWorker() end

	if not best and not skipNetwork then
		setResult("Waiting for Analysis\nالمحركات السحابية تعمل بالتوازي مع المحرك المحلي...", uiRefs.COL.NEUTRAL)
		setConn("مصادر التحليل: Lichess Cloud + ChessVox Stockfish 19 + chess-api + stockfish.online | بحث محلي بالتوازي", uiRefs.COL.NEUTRAL)
		local r, srcs, _, diffNote = queryEngines(fen, turn, function(uci)
			return findLegal(eb, st, turn, uciToMove(uci)) ~= nil
		end, stale, (appState.speedMode == "fast") and {grace = 1.2, total = 5, fast = true} or nil)
		if stale() then localWorkerCancel = true; return end
		local summary = summarizeSources(srcs)
		for _, so in ipairs(srcs) do
			if so.err and string.find(so.err, "illegal move", 1, true) then
				warnText = appendUniqueWarn(warnText, "[!] محرك اقترح نقلة غير قانونية — تم رفضها؛ راجع سجل الحقوق/الدور إذا تكرر ذلك")
				setWarn(warnText)
				break
			end
		end
		if diffNote then
			warnText = appendUniqueWarn(warnText, "[!] " .. diffNote)
			setWarn(warnText)
		end
		if boardChanged(tbl, sig0) then
			localWorkerCancel = true
			setConn("Stale result discarded", uiRefs.COL.WARN)
			fail("تغيّرت الرقعة أثناء التحليل — أُلغي الاقتراح القديم وسيعيد المسح التلقائي قراءة الوضعية الجديدة.")
			return
		end
		if r then
			best = findLegal(eb, st, turn, uciToMove(r.uci))
			if best then
				result = {kind = "external", name = r.name, depth = r.depth, cp = r.cp, mate = r.mate, assumed = r.assumed, pv = r.pv, alts = r.alts}
				connStr = "Connected — " .. summary
				cache = {fen = fen, uci = moveText(best), res = result}
				localWorkerCancel = true
			else
				sfErr = "المحرك السحابي أعاد نقلة لم تعد قانونية؛ تم رفضها. " .. summary
			end
		else
			sfErr = "كل المحركات السحابية فشلت: " .. summary
			connStr = summary
			failCache = {fen = fen, t = tick(), err = sfErr}
		end
	end

	if not best and not localWorkerDone then
		local waitUntil = tick() + math.max(0.5, localBudget + 0.8)
		setResult("Waiting for Analysis\nإكمال البحث المحلي المتدرج...", uiRefs.COL.WARN)
		while not localWorkerDone and tick() < waitUntil do
			if stale() then localWorkerCancel = true; return end
			task.wait(0.05)
		end
		if not localWorkerDone then
			localWorkerCancel = true
			local cancelDeadline = tick() + 1.0
			while not localWorkerDone and tick() < cancelDeadline do task.wait(0.05) end
		end
	end

	if not best and localPack then
		local lb, lsc, ld, lnodes = localPack.move, localPack.score, localPack.depth, localPack.nodes
		if lb and ld >= LOCAL_MIN_DEPTH then
			best, result = lb, localResult(lsc, ld, turn, lnodes)
			connStr = tostring(connStr or "Cloud unavailable") .. " | Concurrent Local Engine"
			result.pv = extractPV(localPack.board, localPack.state, turn, lb, 8)
			result.alts = {}
			local altBudget = math.min(0.9, localBudget * 0.13)
			local altWaitEnd = tick() + 0.6
			while env.__CALocalSearchBusy and not stale() and tick() < altWaitEnd do task.wait(0.02) end
			if not stale() and not env.__CALocalSearchBusy then
				local searchToken = {}
				env.__CALocalSearchBusy = true
				env.__CALocalSearchOwner = searchToken
				local okAlt, alts = pcall(localAlternatives, localPack.board, localPack.state, turn, lb, localPack.rootScores or {}, ld, altBudget, stale, 2)
				if env.__CALocalSearchOwner == searchToken then
					env.__CALocalSearchOwner = nil
					env.__CALocalSearchBusy = false
				end
				if okAlt and type(alts) == "table" then
					for _, al in ipairs(alts) do
						local rr = localResult(al.score, ld, turn, nil)
						result.alts[#result.alts + 1] = {uci = moveToUci(al.m), cp = rr.cp, mate = rr.mate}
					end
				elseif not okAlt then
					diag("local alternatives", alts)
				end
			else
				warnText = appendUniqueWarn(warnText, "تعذّر حساب البدائل المحلية بسبب انشغال محرك البحث؛ النقلة الأساسية لم تتأثر")
				setWarn(warnText)
			end
			if stale() then return end
		else
			sfErr = tostring(sfErr or "") .. "\nالمحرك المحلي أكمل عمق " .. tostring(ld or 0) .. " فقط (المطلوب " .. tostring(LOCAL_MIN_DEPTH) .. ")؛ لم أعرض نقلة غير ناضجة."
		end
	elseif not best and not localPack then
		sfErr = tostring(sfErr or "") .. (localWorkerError and ("\nخطأ المحرك المحلي: " .. localWorkerError)
			or "\nلم يكتمل البحث المحلي ضمن ميزانيته الزمنية.")
	end

	-- الكتاب الافتتاحي آخر احتياط فقط؛ لا يتغلب على نتيجة بحث محلي مكتمل.
	if not best and OPENING_BOOK[shortFen] then
		local m = findLegal(eb, st, turn, uciToMove(OPENING_BOOK[shortFen]))
		if m then best, result = m, {kind = "book", name = "Opening Book (verified legal move only)"} end
	end

	local connColor = (result and (result.kind == "external" or result.kind == "forced")) and uiRefs.COL.OK
		or (result and (result.kind == "localeng" or result.kind == "book") and uiRefs.COL.WARN)
		or uiRefs.COL.BAD
	setConn(connStr or "", connColor)

	if not best then
		fail(tostring(sfErr or "لا يوجد مصدر موثوق") .. "\nلن أعرض نقلة تخمينية.")
		finishReport("No Reliable Move: " .. tostring(sfErr))
		return
	end

	local piece = board[best.r1][best.c1]
	local mt = moveText(best)
	local bestUci = moveToUci(best)
	local extra = best.isCastle and " (تبييت)" or (best.promo and " (ترقية)" or (best.isEP and " (أخذ بالمرور)" or ""))
	local header = KIND_TITLE[result.kind]
	if limited then header = "LIMITED - " .. header end
	local confirmed = (result.kind == "external" or result.kind == "forced") and not limited
	local depthStr = (result.depth and result.depth > 0) and tostring(result.depth) or "n/a"
	local nodesStr = (result.nodes and result.nodes > 0) and (" | Nodes: " .. tostring(result.nodes)) or ""
	local srcLine = result.name .. (result.cached and " (cached)" or "")
	local evalStr = evalDisplay(result)
	local elapsed = tick() - tStart
	local why = explainMove(eb, st, turn, best, result)

	local altLines = {}
	for _, al in ipairs(result.alts or {}) do
		local am = findLegal(eb, st, turn, uciToMove(al.uci))
		if am and moveToUci(am) ~= bestUci and #altLines < 3 then
			altLines[#altLines + 1] = string.format("%d) %s  %s", #altLines + 1, moveToUci(am), evalShort(al))
		end
	end
	local pvOk = validatePV(eb, st, turn, result.pv, bestUci)
	local altText = ""
	if #altLines > 0 then altText = "بدائل: " .. table.concat(altLines, "   ") end
	if pvOk then altText = altText .. ((altText ~= "") and "\n" or "") .. "PV: " .. table.concat(pvOk, " ") end
	if altText == "" then altText = "لا توجد بدائل أو خط لعب متاح من هذا المصدر" end
	setAlt(altText)

	setResult(string.format("[%s]\nBest Move: %s%s (%s)\n%s\nEval: %s | Depth: %s%s | Time: %.1fs\nSource: %s",
		header, mt, extra, piece and piece.name or "?", why, evalStr, depthStr, nodesStr, elapsed, srcLine), confirmed and uiRefs.COL.OK or uiRefs.COL.WARN)
	showVisualHint(piece and piece.obj, grid, best.r2, best.c2)
	if result.kind == "localeng" then
		warnText = appendUniqueWarn(warnText, "[!] المحرك المحلي أضعف بكثير من Stockfish — استخدمه بحذر")
		setWarn(warnText)
	end
	local rep = "Alternatives: " .. ((#altLines > 0) and table.concat(altLines, " ; ") or "none") .. "\nPV: " .. (pvOk and table.concat(pvOk, " ") or "none")
	finishReport(header .. " | Best Move: " .. mt .. extra,
		"Eval: " .. evalStr .. " | Depth: " .. depthStr .. nodesStr .. " | Time: " .. string.format("%.1fs", elapsed) .. " | Source: " .. srcLine .. "\n" .. rep)
end

local function runAnalysis(restart, scanOnly, autoTriggered)
	if not alive then return end
	if busyGen and not restart then
		setConn("Analysis already running...", uiRefs.COL.WARN)
		return
	end
	selectTab("status", true)
	generation += 1
	local myGen = generation
	busyGen = myGen
	highlightFolder:ClearAllChildren()
	uiBoard.clearArrow()
	setWarn("")
	setAlt("")
	setResult("Waiting for Analysis\nجاري المسح...", uiRefs.COL.NEUTRAL)
	setValid("", uiRefs.COL.NEUTRAL)
	setConn("", uiRefs.COL.NEUTRAL)
	task.spawn(function()
		local ok, err = pcall(doAnalysis, myGen, scanOnly, autoTriggered)
		if busyGen == myGen then busyGen = nil end
		if not ok then
			diag("analysis crashed", err)
			if alive and myGen == generation then
				setResult("No Reliable Move\nخطأ داخلي: " .. tostring(err), uiRefs.COL.BAD)
			end
		end
	end)
end

onTap(uiRefs.analyzeBtn, function() runAnalysis(false) end)
onTap(uiRefs.autoScanBtn, function()
	appState.autoScanEnabled = not appState.autoScanEnabled
	env.__CAAutoScanEnabled = appState.autoScanEnabled
	uiRefs.autoScanBtn.Text = appState.autoScanEnabled and "المسح التلقائي · يعمل" or "المسح التلقائي · متوقف"
	uiRefs.autoScanBtn.BackgroundColor3 = appState.autoScanEnabled and uiRefs.UI.teal or uiRefs.UI.inactive
	saveUIPrefs()
	if appState.autoScanEnabled then
		setConn("المسح التلقائي يعمل: ينتظر وضعية مستقرة ثم يحدّث التحليل بعد النقلة.", uiRefs.COL.OK)
	else
		setConn("المسح التلقائي متوقف.", uiRefs.COL.NEUTRAL)
	end
end)

onTap(uiRefs.speedBtn, function()
	cancelRun()
	appState.speedMode = (appState.speedMode == "deep") and "fast" or "deep"
	uiRefs.speedBtn.Text = (appState.speedMode == "fast") and "التحليل · سريع" or "التحليل · عميق"
	cache.fen = nil
	saveUIPrefs()
end)
onTap(uiRefs.stopBtn, function() cancelRun("أُوقف التحليل. اضغط «مسح وتحليل» للبدء من جديد.") end)
onTap(uiRefs.refreshBtn, function() runAnalysis(false, true) end)
onTap(uiRefs.tableBtn, function()
	cancelRun()
	if appState.boardSource == "ScreenUI" or appState.boardSource == "Auto" then
		local physical = (appState.boardSource == "Auto") and listChessTables(true) or {}
		if #physical > 0 then
			local list = physical
			table.sort(list, function(x, y) return x.name < y.name end)
			local nextIdx = 1
			if appState.tableChoice ~= nil then
				nextIdx = 0
				for i, e in ipairs(list) do if e.id == appState.tableChoice or e.name == appState.tableChoice then nextIdx = i + 1 end end
				if nextIdx == 0 then nextIdx = 1 end
			end
			if nextIdx <= #list then
				appState.tableChoice = list[nextIdx].id
				uiRefs.tableBtn.Text = "الطاولة · " .. list[nextIdx].name
			else
				appState.tableChoice = nil
				uiRefs.tableBtn.Text = "الطاولة · تلقائي"
			end
			saveUIPrefs()
			return
		end
		local board, why, count = uiBoard.active(nil, true)
		if board then
			appState.tableChoice = board.id
			uiRefs.tableBtn.Text = "رقعة الواجهة · " .. board.screenGui.Name
			setConn("تم تحديد " .. board.Name .. " (" .. tostring(count) .. " واجهة مرشحة)", uiRefs.COL.OK)
		else
			appState.tableChoice = nil
			uiRefs.tableBtn.Text = "رقعة الواجهة · لم تُكتشف"
			setConn(tostring(why) .. " | " .. tostring(uiBoard.report), uiRefs.COL.WARN)
		end
		saveUIPrefs()
		return
	end
	local list = listChessTables(true)
	if #list == 0 then
		appState.tableChoice = nil
		uiRefs.tableBtn.Text = "الطاولة · تلقائي (لم تُكتشف)"
		saveUIPrefs()
		return
	end
	table.sort(list, function(x, y) return x.name < y.name end)
	local nextIdx = 1
	if appState.tableChoice ~= nil then
		nextIdx = 0
		for i, e in ipairs(list) do if e.id == appState.tableChoice or e.name == appState.tableChoice then nextIdx = i + 1 end end
		if nextIdx == 0 then nextIdx = 1 end
	end
	if appState.tableChoice ~= nil and nextIdx > #list then
		appState.tableChoice = nil
		uiRefs.tableBtn.Text = "الطاولة · تلقائي"
		saveUIPrefs()
		return
	end
	appState.tableChoice = list[nextIdx].id
	uiRefs.tableBtn.Text = "الطاولة · " .. list[nextIdx].name
	saveUIPrefs()
end)
onTap(uiRefs.copyFenBtn, function()
	local fn = setclipboard or toclipboard or (Clipboard and Clipboard.set)
	if type(fn) == "function" and lastFen ~= "" then
		local okc = safe("copy FEN", fn, lastFen)
		uiRefs.copyFenBtn.Text = okc and "تم نسخ FEN" or "تعذّر النسخ"
	else
		uiRefs.copyFenBtn.Text = (lastFen == "") and "لا يوجد FEN بعد" or "لا يوجد حافظة"
	end
	task.delay(1.5, function() if alive then uiRefs.copyFenBtn.Text = "نسخ FEN" end end)
end)

local function refreshTurnButton()
	uiRefs.turnBtn.Text = (turnMode == "Auto") and "الدور · تلقائي"
		or (turnMode == "White" and "الدور · الأبيض يدوياً" or "الدور · الأسود يدوياً")
end
refreshTurnButton()
onTap(uiRefs.turnBtn, function()
	if turnMode == "Auto" then turnMode = "White"
	elseif turnMode == "White" then turnMode = "Black"
	else turnMode = "Auto" end
	env.__CATurnMode = turnMode
	uiRefs.savedUI.turnMode = turnMode
	refreshTurnButton()
	saveUIPrefs()
	cancelRun()
	cache.fen = nil
end)

local function refreshAutoSideButton()
	uiRefs.autoSideBtn.Text = "جهة التحليل · " .. ((appState.autoSide == "Auto" and "كل الأدوار") or (appState.autoSide == "White" and "الأبيض فقط") or "الأسود فقط")
end
refreshAutoSideButton()
onTap(uiRefs.autoSideBtn, function()
	if appState.autoSide == "Auto" then appState.autoSide = "White"
	elseif appState.autoSide == "White" then appState.autoSide = "Black"
	else appState.autoSide = "Auto" end
	env.__CAAutoSide = appState.autoSide
	refreshAutoSideButton()
	saveUIPrefs()
end)

local function currentRec()
	local tbl = findActiveChessTable(appState.tableChoice)
	return tbl and orientStore[tableStableKey(tbl)] or nil
end

onTap(uiRefs.flipBtn, function()
	local rec = currentRec()
	if not rec then setConn("اضغط «مسح وتحليل» أولاً", uiRefs.COL.WARN); return end
	local state = (rec.userCols and 1 or 0) + (rec.userRows and 2 or 0)
	state = (state + 1) % 4
	rec.userCols = (state % 2) == 1
	rec.userRows = state >= 2
	rec.userOrientationTouched = true
	rec.confirmed = false
	rec.how = "user-flipped (unconfirmed)"
	local names = {"تلقائي", "الأعمدة", "الصفوف", "الصفوف + الأعمدة"}
	uiRefs.flipBtn.Text = "الاتجاه · " .. names[state + 1]
	cache.fen = nil
	runAnalysis(true)
end)

onTap(uiRefs.confirmBtn, function()
	local rec = currentRec()
	if not rec then setConn("اضغط «مسح وتحليل» أولاً", uiRefs.COL.WARN); return end
	rec.confirmed = true
	rec.how = "confirmed by user"
	runAnalysis(true)
end)

onTap(uiRefs.copyBtn, function()
	local clipFn = setclipboard or toclipboard or (Clipboard and Clipboard.set)
	if clipFn then
		pcall(function() listChessTables(true) end)
		pcall(function() uiBoard.screenCandidates(true) end)
		local combined = (lastReportText ~= "" and lastReportText or "No analysis report yet.")
			.. "\n\n=== LIVE DISCOVERY DIAGNOSTICS ==="
			.. "\nSelected source: " .. tostring(appState.boardSource or "unknown")
			.. "\nPhysical: " .. tostring(lastPhysicalDiscoveryReport)
			.. "\nScreenUI: " .. tostring(uiBoard.report)
			.. "\nContainers and visible object inventory:\n" .. tostring(uiBoard.runtimeInventory())
		local copied = safe("copy report", clipFn, combined)
		if copied then
			uiRefs.copyBtn.Text = "تم النسخ"
			task.delay(1.5, function() if alive then uiRefs.copyBtn.Text = "نسخ التقرير" end end)
		end
	end
end)


-- مراقبة خفيفة: لا تحلل أثناء حركة القطع، بل بعد 3 قراءات متطابقة للوحة.
-- updateHistoryTracker يُحدّث التبييت وEn passant والترقية من النقلات المرصودة.
task.spawn(function()
	local lastTableName, lastStableSig = nil, nil
	local candidateSig, candidateCount = nil, 0
	local candidateClockSide = nil
	local lastClock = {White = nil, Black = nil}
	local activeClockSide = nil
	local activeClockAt = 0
	local pendingSide = nil
	while alive do
		if appState.autoScanEnabled then
			local tbl = findActiveChessTable(appState.tableChoice)
			if tbl then
				for _, side in ipairs({"White", "Black"}) do
					local value = readClock(tbl, side)
					if value and lastClock[side] and value < lastClock[side] - 0.05 then
						activeClockSide = side
						activeClockAt = tick()
						env.__CALastObservedTurn = {side = side, at = activeClockAt}
					end
					lastClock[side] = value
				end
				local board, grid = uiBoard.fullBoardScan(tbl)
				if board and grid and grid.collisions == 0 and #(grid.unknownOnBoard or {}) == 0
					and grid.orientRec and grid.orientRec.confirmed then
					local sig = boardSig(board)
					if lastTableName ~= tableStableKey(tbl) then
						lastTableName, lastStableSig = tableStableKey(tbl), nil
						candidateSig, candidateCount, pendingSide = sig, 1, nil
						candidateClockSide = activeClockSide
					elseif sig == lastStableSig then
						candidateSig, candidateCount, candidateClockSide = nil, 0, nil
					else
						if candidateSig == sig then candidateCount += 1 else candidateSig, candidateCount, candidateClockSide = sig, 1, activeClockSide end
						if candidateCount >= 3 then
							local firstClockSide = candidateClockSide
							lastStableSig = sig
							candidateSig, candidateCount, candidateClockSide = nil, 0, nil
							local tracked = updateHistoryTracker(tableStableKey(tbl), board, sig)
							local shouldAnalyze = (appState.autoSide == "Auto")
							if not shouldAnalyze then
								if tracked and tracked.nextTurn then
									shouldAnalyze = tracked.nextTurn == appState.autoSide
								elseif activeClockSide and tick() - activeClockAt <= 2.2 then
									shouldAnalyze = activeClockSide == appState.autoSide
								else
									-- حفظ firstClockSide قبل تصفير candidateClockSide أعلاه.
									pendingSide = {sig = sig, untilTime = tick() + 2.5, previousClock = firstClockSide}
								end
							end
							if shouldAnalyze then
								pendingSide = nil
								setConn("Auto scan: move confirmed; analyzing current turn...", uiRefs.COL.NEUTRAL)
								runAnalysis(true, false, true)
							else
								setConn("Auto scan: move recorded; waiting for your side to move.", uiRefs.COL.NEUTRAL)
							end
						end
					end
					if pendingSide and pendingSide.sig == lastStableSig then
						local trackedNow = historyStore[tableStableKey(tbl)]
						local observedTurn = (trackedNow and trackedNow.nextTurn) or
							((activeClockSide and tick() - activeClockAt <= 2.2) and activeClockSide or nil)
						if observedTurn == appState.autoSide then
							pendingSide = nil
							setConn("Auto scan: turn confirmed; analyzing...", uiRefs.COL.NEUTRAL)
							runAnalysis(true, false, true)
						elseif tick() > pendingSide.untilTime then
							pendingSide = nil
							setConn("Auto scan: couldn't identify whose turn it is; no guess was made.", uiRefs.COL.WARN)
						end
					end
				else
					candidateSig, candidateCount, candidateClockSide = nil, 0, nil
				end
			else
				lastTableName, lastStableSig, candidateSig, candidateCount, candidateClockSide, pendingSide = nil, nil, nil, 0, nil, nil
			end
		else
			lastTableName, lastStableSig, candidateSig, candidateCount, candidateClockSide, pendingSide = nil, nil, nil, 0, nil, nil
		end
		task.wait(0.35)
	end
end)

myConns[#myConns + 1] = screenGui.Destroying:Connect(function()
	highlightFolder:ClearAllChildren()
end)
end -- UI/runtime scope