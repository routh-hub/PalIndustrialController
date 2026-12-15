-- Run with Lua 5.4 from the repository root. Only engine objects are mocked.
package.path = "PalIndustrialController/Scripts/?.lua;" .. package.path
local game = require("industrial_game")
local journal = require("industrial_journal")
local function guid(n) return { A=0, B=0, C=0, D=n } end
local function id(n) return ("%032x"):format(n) end
local function obj(t)
    t = t or {}
    function t:IsValid() return not self.stale end
    return t
end
local passed, calls, saved = 0, {}, nil
local function check(label, fn)
    calls, saved = {}, nil
    fn()
    print("ok " .. label)
    passed = passed + 1
end
local function persist(n, evidence)
    assert(not saved and #calls==0)
    saved = { n=n, evidence=evidence }
end
local function abort() error("cannot persist") end

local state = obj({ GuildBelongTo=obj({ BaseCampIds={guid(1),guid(2)}, GetId=function() return guid(6) end }) })
local pawn = obj({ K2_GetActorLocation=function() return {} end })
local pc = obj({
    uid=7, IsLocalController=function(self) return not self.nonlocalPc end,
    HasAuthority=function(self) return self.host == true end,
    K2_GetPawn=function() return pawn end, GetPlayerUId=function(self) return guid(self.uid) end,
})
local function camp(n) return obj({
    guild=6, GetId=function() return guid(n) end, IsAvailable=function() return true end,
    GetGroupIdBelongTo=function(self) return guid(self.guild) end,
}) end
local home, other = camp(1), camp(2)
local bases=obj({
    here=home, GetInRangedBaseCamp=function(self) return self.here end,
    TryGetModel=function(_,g,out)
        out.OutModel=({home,other})[g.D]
        return out.OutModel ~= nil
    end,
})
local models={}
local maps=obj({
    FindConcreteModel=function(_,g) return models[g.D] end, FindModel=function() return obj() end,
})
local function chest(n,c,amount)
    local slot = obj({ StackCount=amount, ItemId={StaticId="Cement"},
        GetSlotId=function() return { ContainerId={ID=guid(n+100)}, SlotIndex=0 } end })
    local container=obj({
        bIsGuildChestContainer=false, ItemSlotArray={slot},
        GetId=function() return {ID=guid(n+100)} end,
        GetItemStackCount64=function() return slot.StackCount end,
    })
    local module=obj({ GetContainer=function() return container end })
    models[n]=obj({
        GetInstanceId=function() return guid(n) end, GetModelInstanceId=function() return guid(n+10) end,
        GetBaseCampIdBelongTo=function() return guid(c) end, GetItemContainerModule=function() return module end,
    })
    return slot
end
local sourceSlot, destSlot = chest(11,2,4), chest(12,1,0)
local net=obj({ RequestMoveToContainer_ToServer=function(_,ticket,dest,from)
    assert(saved and saved.n==4 and ticket.D==500 and dest.ID.D==112)
    assert(#from==1 and from[1].Num==4 and from[1].SlotId.ContainerId.ID.D==111)
    calls[#calls+1]="move"
end })
local transmitter=obj({GetItem=function() return net end})
local util=obj({
    GetLocalPlayerState=function() return state end,GetBaseCampManager=function() return bases end,
    GetMapObjectManager=function() return maps end,GetNetworkTransmitter=function() return transmitter end,
})
function FName(x) return x end
function FindFirstOf(class) if class=="PalPlayerController" then return pc end end
function FindAllOf(class) assert(class=="PalMapObjectItemChestModel");return {models[11],models[12]} end
function StaticFindObject(path)
    if path=="/Script/Pal.Default__PalUtility" then return util end
    if path=="/Script/Engine.Default__KismetGuidLibrary" then return obj({NewGuid=function() return guid(500) end}) end
    assert(path=="/Script/Pal.PalUIConvertItemModel")
    return obj()
end
local factory=obj({
    revision=15, remaining=0, recipe="None", PendingProductNum=0, ProductionState=0, RequestedProductNum=0,
    GetOrderRevision=function(self) return self.revision end,
    GetInstanceId=function() return guid(30) end, GetModelInstanceId=function() return guid(31) end,
    GetBaseCampIdBelongTo=function() return guid(1) end,
    GetCurrentRecipeId=function(self) return self.recipe end, GetRemainCreateNum=function(self) return self.remaining end,
    GetProductSlot=function() return obj({StackCount=0}) end,
})
models[30]=factory
local recipe={id="cement_recipe",count=10,output="Cement"}
local station={id=id(30),camp=id(1),idle=true,model=factory,recipes={[recipe.id]=true}}
local mode,deny,bump=0,0,false
function StaticConstructObject(_,owner)
    assert(owner==pc)
    return obj({
        SelectedProductionMode=mode,
        Initialize=function(_,m) assert(m==factory) end,
        ProductSettingModel=obj({
            SelectRecipe=function(_,r) assert(r==recipe.id) end,CalcMaxProductableNum=function() return 2 end,
            SetProductNumByInput=function(self,n) self.n=n end, GetProductNum=function(self) return self.n end,
            GetRecipeId=function() return recipe.id end,
        }),
        CanStartProduction=function() if bump then factory.revision=16 end; return deny end,
        UpdateProductSetting_TransportToStorage=function() calls[#calls+1]="changed" end,
        StartProduction=function() assert(saved and saved.evidence.revision==15);calls[#calls+1]="order" end,
    })
end

local ctx=assert(game.player(true))
assert(not game.player() and ctx.serverGuest and ctx.currentCamp==id(1))
local snap=game.snapshot(ctx,{storageOnly=true})
assert(snap.chests==2 and snap.stock.Cement==4)
snap.stationIds[station.id],snap.recipes[recipe.id]=station,recipe
local request={source=id(2),destination=id(1),item="Cement",amount=10}
local function order(persistFn) return game.requestGuestOrder(ctx,snap,station,recipe,4,persistFn or persist) end
local function move(persistFn) return game.requestGuestMove(ctx,snap,request,persistFn or persist) end

check("native guest order journals actual batches and revision before one request",function()
    assert(order()==true and saved.n==2 and #calls==1 and calls[1]=="order")
    assert(factory.revision==15 and factory.remaining==0)
end)
check("asynchronous production receipt carries requester, recipe and batch counts",function()
    factory.revision,factory.remaining,factory.recipe=16,1,recipe.id
    factory.RequestedProductNum,factory.CurrentRecipeRequestPlayerUId=2,guid(7)
    local rev,uid,r,left,total=game.guestOrderState(station)
    assert(rev==16 and uid==ctx.playerId and r==recipe.id and left==1 and total==2)
    assert(not order() and not saved)
    factory.revision,factory.remaining,factory.recipe=15,0,"None"
    factory.RequestedProductNum,factory.CurrentRecipeRequestPlayerUId=0,nil
end)
check("registration and native reservation changes block dispatch",function()
    models[30]=nil;assert(not order());models[30]=factory
    factory.PendingProductNum=1;assert(not order());factory.PendingProductNum=0
    factory.ProductionState=2;assert(not order());factory.ProductionState=0
    mode=1;assert(not order());mode=0
    deny=4;assert(not order());deny=0
    bump=true;assert(not order());bump=false;factory.revision=15
    assert(#calls==0 and not saved)
end)
check("guest order requires a valid station and revision",function()
    factory.revision=nil;assert(not order());factory.revision=15
    factory.revision=1.1;assert(not order());factory.revision=15
    factory.stale=true;assert(not game.guestOrderState(station) and not order());factory.stale=nil
    station.recipes[recipe.id]=nil;assert(not order());station.recipes[recipe.id]=true
    assert(not saved and #calls==0)
end)
check("a guest cannot use host setup or cross-base production",function()
    assert(not game.startOrder(ctx,station,recipe,1,persist))
    station.camp=id(2);assert(not order());station.camp=id(1)
    for _,batches in ipairs({0,-1,1.5,math.huge,0/0}) do
        assert(not game.requestGuestOrder(ctx,snap,station,recipe,batches,persist))
    end
    assert(not saved and #calls==0)
end)
check("guest transfer issues only one native request without assuming immediate replication",function()
    assert(move()==true and #calls==1 and calls[1]=="move")
    local e=saved.evidence
    assert(journal.validMoveEvidence(e) and e.source==id(111) and e.destination==id(112))
    assert(e.beforeSource==4 and e.beforeDestination==0 and e.ticket==id(500))
    assert(sourceSlot.StackCount==4 and destSlot.StackCount==0)
    assert(not game.move(ctx,snap,request,persist))
end)
check("stale access modules on either chest block requests before journalling",function()
    for _,n in ipairs({11,12}) do
        for _,getter in ipairs({"GetPasswordLockModule","GetGuildSecurityModule"}) do
            models[n][getter]=function() return obj({stale=true}) end
            assert(not move() and not saved and #calls==0)
            models[n][getter]=nil
        end
    end
end)
check("rejected or failed journal prevents native requests",function()
    for _,action in ipairs({order,move}) do
        assert(not pcall(action,abort))
        assert(not action(function() return false end))
    end
    assert(#calls==0)
end)
check("uncertain network delivery retains original evidence and is not retried",function()
    local send=net.RequestMoveToContainer_ToServer
    function net:RequestMoveToContainer_ToServer(...)
        send(self,...)
        error("connection lost during request")
    end
    assert(not pcall(move) and #calls==1 and saved.n==4 and saved.evidence.ticket==id(500))
    net.RequestMoveToContainer_ToServer=send
end)
check("stale player, world position and nonlocal controller cannot submit",function()
    pc.uid=8;assert(not order() and not move());pc.uid=7
    bases.here=other;assert(not order() and not move());bases.here=home
    pc.nonlocalPc=true;assert(not order() and not move());pc.nonlocalPc=false
    pc.host=true;assert(not order() and not move());pc.host=false
    assert(not saved and #calls==0)
end)
check("cross-guild, private, unreplicated and moved containers are refused",function()
    other.guild=8;assert(not move());other.guild=6
    models[11].PrivateLockPlayerUId=guid(8);assert(not move());models[11].PrivateLockPlayerUId=nil
    local chest12=models[12];models[12]=nil;assert(not move());models[12]=chest12
    snap.incomplete=true;assert(not move());snap.incomplete=nil
    request.destination=id(2);assert(not move());request.destination=id(1)
    for _,n in ipairs({0,-1,0.5,math.huge,0/0}) do request.amount=n;assert(not move()) end
    request.amount=10
    assert(not saved and #calls==0)
end)
print(("%d guest native request cases passed (Lua 5.4)"):format(passed))
