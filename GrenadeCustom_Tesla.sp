#include <source2mod/api>
#include <source2mod/netmessage_ids>

#pragma semicolon 1
#pragma newdecls required

public Plugin myinfo =
{
    name        = "GrenadeCustom_Tesla",
    author      = "MRK_333",
    description = "",
    version     = "1.0.0",
    url         = ""
};

// ===== Основное =====
#define TESLA_RADIUS            300.0   // радиус поражения
#define TESLA_DAMAGE            15      // урон за удар
#define TESLA_MAX_TARGETS       5       // сколько ближайших игроков за удар
#define TESLA_STRIKES           5       // сколько ударов делает граната
#define TESLA_INTERVAL          1.0     // секунд между ударами (первый — через TESLA_INTERVAL после активации)
#define TESLA_SLOWDOWN          0.2     // m_flVelocityModifier жертвы после удара

// ===== Молния от гранаты к игроку (CP0 = граната, CP1 = игрок) =====
#define TESLA_BOLT_LIFE         0.3     // сколько висит разряд после удара
#define TESLA_BOLT_HEIGHT       45.0    // куда бьёт по высоте (45 ≈ грудь)
#define TESLA_BOLT_FOLLOW       1       // 1 — конец молнии следует за игроком, 0 — нет

// ===== Звук и килфид =====
#define TESLA_STRIKE_SOUND      "Breakable.Spark"      // soundevent на жертве и вместо взрыва ("" — без звука)
#define TESLA_CHARGE_SOUND      "Weapon_Taser.ChargeNotReady"
#define TESLA_KILLFEED_WEAPON   "taser" // иконка в килфиде

// ===== Тряска экрана жертвы =====
#define TESLA_SHAKE_AMPLITUDE   10.0
#define TESLA_SHAKE_FREQUENCY   5.0
#define TESLA_SHAKE_DURATION    2.0

#define PARTICLE_NADE           "particles/cs2craft/lightning/lightning_nade.vpcf"
#define PARTICLE_BOLT           "particles/cs2craft/lightning/lightning.vpcf"

#define DECOY_DEF_INDEX_TASER   31      // decoy «стреляет» звуками тазера
#define MAX_GRENADES            32
#define MAX_SLOTS               64

// Активные гранаты
CDecoyProjectile    g_Decoy[MAX_GRENADES];
CParticleSystem     g_Effect[MAX_GRENADES];
CCSPlayerController g_Owner[MAX_GRENADES];
int                 g_OwnerTeam[MAX_GRENADES];
int                 g_StrikesLeft[MAX_GRENADES];

// Слот жертвы, которой сейчас наносится урон молнией (для иконки в килфиде)
int g_TeslaVictimSlot = -1;

int g_HashExplode;
int g_HashExplodeDistant;

IGameSystem g_System;

public void OnPluginStart()
{
    ClearGrenades();

    g_System = new IGameSystem("GrenadeCustom_Tesla");
    g_System.Hook(GameSystemEvent_BuildGameSessionManifest, OnBuildManifest);
    g_System.Register();

    g_HashExplode = Source2ModSounds.HashSoundName("BaseGrenade.Explode");
    g_HashExplodeDistant = Source2ModSounds.HashSoundName("BaseGrenade.ExplodeDistant");
    Source2ModSounds.HookSound(OnSound);

    Source2ModEntities.AddEntityListener(_, OnDecoySpawned, _, _, "decoy_projectile");

    Source2ModEvents.HookGameEvent("decoy_started", OnDecoyStarted, true);
    Source2ModEvents.HookGameEvent("decoy_detonate", OnDecoyDetonate, true);
    Source2ModEvents.HookGameEvent("player_death", OnPlayerDeathPre, false);
}

public void Source2Mod_OnLevelInit(const char[] mapName, const char[] mapEntities, const char[] oldLevel, const char[] landmarkName, bool loadGame, bool background)
{
    ClearGrenades();
}

void OnBuildManifest(IGameSystem system, GameSystemEvent event, GameSystemMessage msg)
{
    msg.AddResource(PARTICLE_NADE);
    msg.AddResource(PARTICLE_BOLT);
}

// ================= Граната =================

void OnDecoySpawned(CEntityInstance entity)
{
    Source2ModScheduler.NextFrame(Frame_SetDecoyWeapon, entity);
}

void Frame_SetDecoyWeapon(CDecoyProjectile decoy)
{
    if (decoy.IsValid())
        decoy.m_decoyWeaponDefIndex = DECOY_DEF_INDEX_TASER;
}

public Source2ModAction OnDecoyStarted(IGameEvent event, bool post, bool &dontBroadcast)
{
    CDecoyProjectile decoy = view_as<CDecoyProjectile>(CBaseEntity.FromIndex(event.GetInt("entityid")));
    if (!decoy.IsValid())
        return Action_Ignore;

    int g = FindFreeSlot();
    if (g == -1)
        return Action_Ignore;

    Source2ModScheduler.NextFrame(Frame_SetDecoyExpire, decoy);

    CCSPlayerController owner = event.GetPlayerController("userid");

    g_Decoy[g] = decoy;
    g_Owner[g] = owner;
    g_OwnerTeam[g] = owner.IsValid() ? owner.GetTeam() : CS_TEAM_NONE;
    g_StrikesLeft[g] = TESLA_STRIKES;

    Source2ModScheduler.AddTimer(TESLA_INTERVAL, Timer_Strike, decoy, TIMER_FLAG_NO_MAPCHANGE);

    // Эффект на гранате: бесконечный партикл, удаляется в FinishGrenade
    float center[3];
    center[0] = event.GetFloat("x");
    center[1] = event.GetFloat("y");
    center[2] = event.GetFloat("z") + 1.0;

    float angles[3];
    angles[1] = Source2ModMath.RandomFloat(0.0, 360.0);

    g_Effect[g] = SpawnParticle(PARTICLE_NADE, center, angles);
    if (g_Effect[g].IsValid())
        Source2ModEntities.AcceptInput(g_Effect[g], "SetParent", decoy, g_Effect[g], "!activator");

    Source2ModSounds.EmitSoundFromEntity(decoy, TESLA_CHARGE_SOUND);

    return Action_Ignore;
}

// Игра не должна взорвать гранату раньше последнего удара — удаляем её сами
void Frame_SetDecoyExpire(CDecoyProjectile decoy)
{
    if (decoy.IsValid())
        decoy.m_fExpireTime = Source2ModApi.GetGlobalVars().curtime + TESLA_STRIKES * TESLA_INTERVAL + 1.0;
}

// Удар каждые TESLA_INTERVAL секунд, после последнего граната исчезает
void Timer_Strike(CDecoyProjectile decoy)
{
    int g = FindGrenade(decoy);
    if (g == -1)
        return;     // граната уже удалена

    Strike(g);

    if (--g_StrikesLeft[g] > 0)
        Source2ModScheduler.AddTimer(TESLA_INTERVAL, Timer_Strike, decoy, TIMER_FLAG_NO_MAPCHANGE);
    else
        FinishGrenade(g);
}

public Source2ModAction OnDecoyDetonate(IGameEvent event, bool post, bool &dontBroadcast)
{
    int g = FindGrenade(CBaseEntity.FromIndex(event.GetInt("entityid")));
    if (g != -1)
        FinishGrenade(g);

    return Action_Ignore;
}

// Взрыв decoy заменяем на TESLA_STRIKE_SOUND (или тишину)
Source2ModAction OnSound(ISource2ModSound sound)
{
    int hash = sound.GetNameHash();
    if (hash != g_HashExplode && hash != g_HashExplodeDistant)
        return Action_Ignore;

    CBaseEntity source = CBaseEntity.FromIndex(sound.GetSourceEntityIndex());
    if (!source.IsValid())
        return Action_Ignore;

    char classname[32];
    source.GetClassname(classname, sizeof(classname));
    if (!Source2ModUtils.Equal(classname, "decoy_projectile"))
        return Action_Ignore;

    if (TESLA_STRIKE_SOUND[0] != '\0')
        Source2ModSounds.EmitSoundFromEntity(source, TESLA_STRIKE_SOUND);

    return Action_Supersede;
}

void FinishGrenade(int g)
{
    if (g_Effect[g].IsValid())
        g_Effect[g].Remove();

    if (g_Decoy[g].IsValid())
        g_Decoy[g].Remove();

    g_Decoy[g] = NULL_ENTITY;
    g_Effect[g] = NULL_ENTITY;
    g_Owner[g] = NULL_ENTITY;
}

int FindGrenade(CBaseEntity decoy)
{
    for (int g = 0; g < MAX_GRENADES; g++)
    {
        if (g_Decoy[g] == decoy)
            return g;
    }
    return -1;
}

// Свободный слот — тот, чья граната уже не существует (в т.ч. удалена без детонации)
int FindFreeSlot()
{
    for (int g = 0; g < MAX_GRENADES; g++)
    {
        if (!g_Decoy[g].IsValid())
        {
            FinishGrenade(g);
            return g;
        }
    }
    return -1;
}

void ClearGrenades()
{
    for (int g = 0; g < MAX_GRENADES; g++)
    {
        g_Decoy[g] = NULL_ENTITY;
        g_Effect[g] = NULL_ENTITY;
        g_Owner[g] = NULL_ENTITY;
    }
}

// ================= Удар =================

void Strike(int g)
{
    CDecoyProjectile decoy = g_Decoy[g];
    if (!decoy.IsValid())
        return;

    float center[3], start[3];
    decoy.GetAbsOrigin(center);
    center[2] += 1.0;
    start = center;
    start[2] += 8.0;    // чуть выше пола

    // Кандидаты в радиусе и в прямой видимости
    int slots[MAX_SLOTS];
    float dists[MAX_SLOTS];
    int count = 0;

    int maxClients = Source2ModApi.GetGlobalVars().maxClients;
    for (int i = 0; i < maxClients && i < MAX_SLOTS; i++)
    {
        CCSPlayerController player = CCSPlayerController.FromSlot(CPlayerSlot(i));
        if (!IsValidTarget(player, g))
            continue;

        CCSPlayerPawn pawn = player.GetPlayerPawn();

        float origin[3];
        pawn.GetAbsOrigin(origin);

        float dist = Source2ModMath.VectorDistance(origin, center);
        if (dist > TESLA_RADIUS || !CanHit(start, origin, decoy))
            continue;

        slots[count] = i;
        dists[count] = dist;
        count++;
    }

    Source2ModSounds.EmitSoundFromEntity(decoy, TESLA_CHARGE_SOUND);

    // TESLA_MAX_TARGETS ближайших
    for (int n = 0; n < TESLA_MAX_TARGETS && n < count; n++)
    {
        int best = n;
        for (int k = n + 1; k < count; k++)
        {
            if (dists[k] < dists[best])
                best = k;
        }

        int tmpSlot = slots[n];  slots[n] = slots[best];  slots[best] = tmpSlot;
        float tmpDist = dists[n]; dists[n] = dists[best]; dists[best] = tmpDist;

        HitPlayer(g, center, CCSPlayerController.FromSlot(CPlayerSlot(slots[n])));
    }
}

void HitPlayer(int g, const float center[3], CCSPlayerController victim)
{
    CCSPlayerPawn pawn = victim.GetPlayerPawn();

    float hitPos[3];
    pawn.GetAbsOrigin(hitPos);
    hitPos[2] += TESLA_BOLT_HEIGHT;

    SpawnBolt(center, hitPos, pawn);

    if (TESLA_STRIKE_SOUND[0] != '\0')
        Source2ModSounds.EmitSoundFromEntity(pawn, TESLA_STRIKE_SOUND);

    ApplyScreenShake(victim);

    // Урон через игру: атакующий — бросивший гранату, убийство засчитывается ему
    CCSPlayerController attacker = g_Owner[g].IsValid() ? g_Owner[g] : view_as<CCSPlayerController>(NULL_ENTITY);

    g_TeslaVictimSlot = victim.GetSlot();
    victim.TakeDamage(attacker, TESLA_DAMAGE, DMG_SHOCK);
    g_TeslaVictimSlot = -1;

    Source2ModScheduler.NextFrame(Frame_Slowdown, pawn);
}

void Frame_Slowdown(CCSPlayerPawn pawn)
{
    if (pawn.IsValid() && pawn.IsAlive())
        pawn.m_flVelocityModifier = TESLA_SLOWDOWN;
}

bool IsValidTarget(CCSPlayerController player, int g)
{
    if (!player.IsValid() || !player.m_bPawnIsAlive)
        return false;

    int team = player.GetTeam();
    if (team != CS_TEAM_T && team != CS_TEAM_CT)
        return false;

    if (!player.GetPlayerPawn().IsValid())
        return false;

    // Бросивший гранату тоже получает урон, его союзники — нет
    if (g_Owner[g].IsValid() && g_Owner[g].GetSlot() == player.GetSlot())
        return true;

    return g_OwnerTeam[g] == CS_TEAM_NONE || team != g_OwnerTeam[g];
}

// Луч сталкивается только с геометрией карты: игроки и пропы его не блокируют.
// Добавь CONTENTS_WINDOW_BIT, если стекло должно блокировать молнию.
bool CanHit(const float start[3], const float origin[3], CBaseEntity grenade)
{
    float chest[3];
    chest = origin;
    chest[2] += TESLA_BOLT_HEIGHT;

    int mask[2];
    Mask_Clear(mask);
    Mask_Add(mask, CONTENTS_SOLID_BIT);
    Mask_Add(mask, CONTENTS_WORLD_GEOMETRY_BIT);
    Mask_Add(mask, CONTENTS_STATIC_LEVEL_BIT);

    TraceOptions options = new TraceOptions();
    options.SetInteractsWith(mask);

    TraceResult tr = Source2ModTrace.TraceEndShape(start, chest, grenade, options);
    bool hit = tr.DidHit();

    delete tr;
    delete options;
    return !hit;
}

// ================= Килфид =================

public Source2ModAction OnPlayerDeathPre(IGameEvent event, bool post, bool &dontBroadcast)
{
    if (g_TeslaVictimSlot == -1)
        return Action_Ignore;

    CCSPlayerController victim = event.GetPlayerController("userid");
    if (!victim.IsValid() || victim.GetSlot() != g_TeslaVictimSlot)
        return Action_Ignore;

    event.SetString("weapon", TESLA_KILLFEED_WEAPON);
    return Action_Override;
}

// ================= Эффекты =================

// CP0 — позиция самого партикла (граната), CP1 — сущность-цель на игроке
void SpawnBolt(const float from[3], const float to[3], CCSPlayerPawn victimPawn)
{
    // Точка-цель: должна быть сетевой сущностью, иначе клиент не узнает, где CP1
    static int counter;
    char name[32];
    Source2ModApi.Format(name, sizeof(name), "tesla_cp_%d", ++counter);

    // effect_name нужен только чтобы движок не ругался «no particle system name specified»;
    // start_active 0 — сам эффект на цели не запускается
    StringMap targetKv = new StringMap();
    targetKv.SetString("targetname", name);
    targetKv.SetString("effect_name", PARTICLE_BOLT);
    targetKv.SetString("start_active", "0");
    CBaseEntity target = Source2ModEntities.SpawnEntityByClassname("info_particle_system", targetKv, to);
    delete targetKv;

    if (!target.IsValid())
        return;

#if TESLA_BOLT_FOLLOW
    Source2ModEntities.AcceptInput(target, "SetParent", victimPawn, target, "!activator");
#endif

    float dir[3], angles[3];
    dir[0] = to[0] - from[0];
    dir[1] = to[1] - from[1];
    dir[2] = to[2] - from[2];
    Source2ModMath.VectorAngles(dir, angles);

    StringMap kv = new StringMap();
    kv.SetString("effect_name", PARTICLE_BOLT);
    kv.SetString("cpoint1", name);
    kv.SetString("start_active", "1");
    CBaseEntity bolt = Source2ModEntities.SpawnEntityByClassname("info_particle_system", kv, from, angles);
    delete kv;

    DataPack pack = new DataPack();
    pack.WriteCell(bolt);
    pack.WriteCell(target);
    Source2ModScheduler.AddTimer(TESLA_BOLT_LIFE, Timer_RemoveBolt, pack, TIMER_FLAG_NO_MAPCHANGE);
}

void Timer_RemoveBolt(DataPack pack)
{
    pack.Reset();
    CBaseEntity bolt = pack.ReadCell();
    CBaseEntity target = pack.ReadCell();
    delete pack;

    if (bolt.IsValid())
        bolt.Remove();
    if (target.IsValid())
        target.Remove();
}

CParticleSystem SpawnParticle(const char[] effect, const float pos[3], const float angles[3])
{
    StringMap kv = new StringMap();
    kv.SetString("effect_name", effect);
    kv.SetString("start_active", "1");
    CParticleSystem particle = view_as<CParticleSystem>(Source2ModEntities.SpawnEntityByClassname("info_particle_system", kv, pos, angles));
    delete kv;

    if (particle.IsValid())
        Source2ModEntities.AcceptInput(particle, "Start");

    return particle;
}

void ApplyScreenShake(CCSPlayerController player)
{
    NetMessage msg = Source2ModNetworkMessages.AllocateNetMessageByID(UM_Shake);
    if (msg == null)
        return;

    Source2ModNetworkMessages.SetFloat(msg, "duration", TESLA_SHAKE_DURATION);
    Source2ModNetworkMessages.SetFloat(msg, "amplitude", TESLA_SHAKE_AMPLITUDE);
    Source2ModNetworkMessages.SetFloat(msg, "frequency", TESLA_SHAKE_FREQUENCY);
    Source2ModNetworkMessages.SetUInt32(msg, "command", SHAKE_START);

    Source2ModNetworkMessages.SendMessage(msg, UM_Shake, player.GetPlayerSlot());
    Source2ModNetworkMessages.DeallocateNetMessage(msg);
}
