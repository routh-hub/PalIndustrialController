-- Lua 5.4. Dedicated entry points, actual storage/identity/permission code.
package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path
local game = require("industrial_game")
local shared = require("industrial_shared_storage")
local function guid(d) return {A=0, B=0, C=0, D=d} end
local function yes() return true end
local function obj(t) t = t or {}; t.IsValid = yes; return t end
local function camp(n, guild)
    local storage = obj({ContainerInfos={}, OwnerBaseCampId=guid(n)})
    local stack = obj({ItemStackRepInfoArray={Items={}}, OwnerBaseCampId=guid(n)})
    function storage:OnAvailableConcreteModel_ServerInternal(chest)
        self.ContainerInfos[#self.ContainerInfos+1] = {Type=0, OwnerMapObjectConcreteModelInstanceId=chest:GetInstanceId()}
        if self.fail then error("after registering") end
    end
    function storage:OnNotAvailableConcreteModel_ServerInternal(chest)
        if self.stuck then return end
        for i, row in ipairs(self.ContainerInfos) do
            if row.OwnerMapObjectConcreteModelInstanceId.D==chest.id then table.remove(self.ContainerInfos,i); break end
        end
    end
    function stack:OnAvailableConcreteModel(chest)
        table.insert(self.ItemStackRepInfoArray.Items,{MapObjectConcreteModelInstanceId=chest:GetInstanceId()})
    end
    function stack:OnNotAvailableConcreteModel(chest)
        for i, row in ipairs(self.ItemStackRepInfoArray.Items) do
            if row.MapObjectConcreteModelInstanceId.D==chest.id then table.remove(self.ItemStackRepInfoArray.Items,i); break end
        end
    end
    return obj({GetId=function() return guid(n) end, GetGroupIdBelongTo=function() return guid(guild) end,
        IsAvailable=yes, ModuleArray={storage,stack}, storage=storage, stack=stack})
end

local function fixture(g)
    g = g or 30
    local a,b = camp(10,g),camp(11,g)
    local bases, models = {[10]=a,[11]=b},{}
    local chest = obj({id=20, home=10, PrivateLockPlayerUId=guid(0), box=obj({bIsGuildChestContainer=false}),
        GetBaseCampIdBelongTo=function(self) return guid(self.home) end,
        GetInstanceId=function(self) return guid(self.id) end, GetModelInstanceId=function() return guid(123) end,
        GetGuildSecurityModule=function(self) return self.security end,
        GetPasswordLockModule=function(self) return self.password end,
        GetItemContainerModule=function(self) return obj({GetContainer=function() return self.box end}) end})
    models[20]=chest
    a.storage:OnAvailableConcreteModel_ServerInternal(chest)
    a.stack:OnAvailableConcreteModel(chest)
    local ctx = {guild=game.guid(guid(g)), world="A", serverOnly=true,
        gameState=obj({HasAuthority=yes}), playerId=game.guid(guid(99)), memberUids={guid(99),guid(101)},
        pc=obj({HasAuthority=yes,IsLocalController=function() return false end,GetPlayerUId=function() return guid(99) end}),
        playerState=obj({GuildBelongTo=obj({BaseCampIds={guid(10),guid(11)},GetId=function() return guid(g) end})}),
        mapManager=obj({FindConcreteModel=function(_,id) return models[id.D] end,FindModel=function()return obj() end}),
        baseManager=obj({TryGetModel=function(_,id,out) out.OutModel=bases[id.D]; return out.OutModel~=nil end}),
        findAllOf=function(class) if class=="PalMapObjectItemChestModel" then return {chest, chest} end;return {} end}
    return ctx,chest,b,a,models,bases
end
local total=0
local function check(label,fn) fn(fixture()); total=total+1; print("ok "..label) end
local function plain(t)
    assert(type(t)=="table" and getmetatable(t)==nil)
    for key,v in pairs(t) do
        assert(type(key)=="string")
        if type(v)=="table" then plain(v) else assert(type(v)=="number" or type(v)=="string") end
    end
end
check("ordinary home to empty remote plus replicated stock, idempotent and clean on logout",function(ctx,chest,b,a)
    local saved,s = shared.syncServerGuild(ctx)
    assert(saved and s.links==1 and s.chests==1 and s.camps==2 and not s.err)
    plain(saved)
    saved,s=shared.syncServerGuild(ctx,saved)
    assert(s.links==1 and #b.storage.ContainerInfos==1 and #b.stack.ItemStackRepInfoArray.Items==1)
    ctx.playerState,ctx.pc,ctx.memberUids=nil,nil,nil
    saved,s=shared.clearServerGuild(ctx,saved)
    assert(not saved and not s.err and #b.storage.ContainerInfos==0 and #b.stack.ItemStackRepInfoArray.Items==0)
    assert(#a.storage.ContainerInfos==1 and #a.stack.ItemStackRepInfoArray.Items==1)
    assert(shared.getStatus().injectedLinks==0)
end)
check("existing native and third party rows never owned",function(ctx,chest,b)
    b.storage:OnAvailableConcreteModel_ServerInternal(chest)
    b.stack:OnAvailableConcreteModel(chest)
    local saved,s=shared.syncServerGuild(ctx)
    assert(saved==nil and s.links==0)
    assert(not shared.clearServerGuild(ctx,saved))
    assert(#b.storage.ContainerInfos==1 and #b.stack.ItemStackRepInfoArray.Items==1)
end)
check("partial ownership preserves native storage and cleans only injected stack",function(ctx,chest,b)
    b.storage:OnAvailableConcreteModel_ServerInternal(chest)
    local saved=assert(shared.syncServerGuild(ctx))
    assert(not shared.clearServerGuild(ctx,saved))
    assert(#b.storage.ContainerInfos==1 and #b.stack.ItemStackRepInfoArray.Items==0)
end)
local function security() return obj({bIsGuildChestModule=false,IsRoleAllowed=yes,CheckGuildSecurityAccess=yes}) end
for _,bad in ipairs({
    {"private even for owner",function(c) c.PrivateLockPlayerUId=guid(99) end},
    {"unreadable private ownership",function(c) c.PrivateLockPlayerUId=nil end},
    {"password even with cached authorization",function(c) c.password=obj({LockState=0,PlayerInfos={{TrySuccessCache=true,PlayerUId=guid(99)}}}) end},
    {"guild chest",function(c) c.box.bIsGuildChestContainer=true end},
    {"unknown container class",function(c) c.box.bIsGuildChestContainer=nil end},
    {"role restriction even if no one currently has it",function(c) c.security=security();c.security.IsRoleAllowed=function(_,role)return role~=4 end end},
    {"offline member denied",function(c) c.security=security();c.security.CheckGuildSecurityAccess=function(_,uid) return uid.D~=101 end end},
    {"missing security accessor",function(c) c.GetGuildSecurityModule=nil end},
    {"invalid security module",function(c) c.security={IsValid=function() return false end} end},
    {"invalid password module",function(c) c.password={IsValid=function() error("invalid module") end} end},
    {"missing member roster",function(_,ctx) ctx.memberUids={} end},
    {"non chest home registration",function(_,_,a) a.storage.ContainerInfos[1].Type=2 end},
    {"unknown home row type",function(_,_,a) a.storage.ContainerInfos[1].Type=nil end},
}) do
    check("reject and revoke "..bad[1],function(ctx,chest,b,a)
        local saved=assert(shared.syncServerGuild(ctx))
        bad[2](chest,ctx,a)
        assert(not shared.syncServerGuild(ctx,saved))
        assert(#b.storage.ContainerInfos==0 and #b.stack.ItemStackRepInfoArray.Items==0)
        assert(not shared.syncServerGuild(ctx))
    end)
end
check("late stale target cannot orphan earlier registrations",function(ctx,chest,b,a,models,bases)
    local third=camp(12,30)
    third.GetId=function() error("unloaded") end
    bases[12]=third
    table.insert(ctx.playerState.GuildBelongTo.BaseCampIds,guid(12))
    local saved,s=shared.syncServerGuild(ctx)
    assert(not saved and s.err=="camp_identity" and #b.storage.ContainerInfos==0)
end)
check("world, guild, authority isolation",function(ctx,chest,b)
    local saved=assert(shared.syncServerGuild(ctx))
    local other=fixture(500)
    assert(shared.clearServerGuild(other,saved)==saved)
    ctx.world="B"
    assert(shared.clearServerGuild(ctx,saved)==saved)
    ctx.world="A";ctx.gameState.HasAuthority=function() return false end
    assert(shared.clearServerGuild(ctx,saved)==saved and #b.storage.ContainerInfos==1)
end)
check("unconfirmed unlink retries, new native homes preserved",function(ctx,chest,b)
    local saved=assert(shared.syncServerGuild(ctx))
    b.storage.stuck=true
    local pending,s=shared.clearServerGuild(ctx,saved)
    assert(s.err=="cleanup_pending" and pending)
    b.storage.stuck=false
    assert(not shared.clearServerGuild(ctx,pending) and #b.storage.ContainerInfos==0)
    saved=assert(shared.syncServerGuild(ctx))
    chest.home=11
    assert(not shared.clearServerGuild(ctx,saved) and #b.storage.ContainerInfos==1)
end)
check("registered after an exception, later cleanup uses verified identity",function(ctx,_,b)
    b.storage.fail=true
    local saved,s=shared.syncServerGuild(ctx)
    assert(saved and s.err=="registration_failed" and #b.storage.ContainerInfos==1)
    assert(not shared.clearServerGuild(ctx,saved) and #b.storage.ContainerInfos==0)
end)
check("replacement module not modified by prior receipt",function(ctx,chest,b,_,models,bases)
    local saved=assert(shared.syncServerGuild(ctx))
    local replaced=camp(11,30)
    bases[11]=replaced
    replaced.storage:OnAvailableConcreteModel_ServerInternal(chest)
    assert(not shared.clearServerGuild(ctx,saved))
    assert(#replaced.storage.ContainerInfos==1 and #b.storage.ContainerInfos==1)
end)
check("sec reads all members and all roles, missing stack does not block physical linking",function(ctx,chest,b)
    chest.security=security()
    b.ModuleArray[2]=nil
    local saved,s=shared.syncServerGuild(ctx)
    assert(saved and not s.err and s.links==1)
    assert(not shared.clearServerGuild(ctx,saved))
end)
print(total.." dedicated guild sharing cases passed (Lua 5.4)")
