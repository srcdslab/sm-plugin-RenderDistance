#pragma semicolon 1

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <clientprefs>
#include <multicolors>

#pragma newdecls required

// SolidType_t and SolidFlags_t values from the SDK (public/const.h)
#define SOLID_NONE 0
#define SOLID_BBOX 2
#define FSOLID_FORCE_WORLD_ALIGNED 0x0040

// Seconds without any user before the entities get unhooked, so that spamming
// +renderdistance/-renderdistance does not hook and unhook every entity each time
#define UNHOOK_DELAY 5.0

// Limits of the render distance, the same as the distance menu
#define DISTANCE_MIN 800
#define DISTANCE_MAX 4000

static const char entityList[][] = { "env_entity_igniter", "env_explosion", "env_fade", "env_fire", "env_hudhint", \
									"env_physexplosion", "env_sprite", "env_sun", \
									"func_breakable", "func_brush", "func_bomb_target", "func_button", "func_door", \
									"func_dustmotes", "func_physbox_multiplayer", "info_overlay", "info_particle_system", \
									"info_player_counterterrorist", "info_player_terrorist", "infodecal", \
									"item_assaultsuit", "item_defuser", "item_kevlar", \
									"light", "light_environment", "light_spot", "move_rope", "path_track", "planted_c4", \
									"point_viewcontrol", "shadow_control", "vgui_screen", "worldspawn"};

bool bEnabled[MAXPLAYERS + 1],
	bBind[MAXPLAYERS + 1],
	bHolding[MAXPLAYERS + 1],
	bDontRenderFire[MAXPLAYERS + 1],
	bNeedHook[MAXPLAYERS + 1],
	bHooked = false,
	bUnhookPending = false;
	
int iDistance[MAXPLAYERS + 1],
	iFlameEntity = -1,
	iHookUsers = 0;
	
Cookie hCookieEnabled,
	hCookieBind,
	hCookieDistance,
	hCookieRenderFire;

// entityList as a set, filled once: OnEntityCreated runs for every entity
StringMap g_smEntityList;

// Refs of the entities DoTransmit applies to. They get the SetTransmit hook
// only while at least one client needs it (iHookUsers > 0)
ArrayList g_aEntities;

bool g_bLate = false;

// Menu of this plugin each client has on screen, cancelled in OnPluginEnd
Menu g_hClientMenu[MAXPLAYERS + 1];

public Plugin myinfo = 
{
	name = "Render Distance Control",
	author = "null138 & (ty ZombieFeyk)",
	description = "Sets entities render distance and etc for players",
	version = "3.0.13",
	url = "https://steamcommunity.com/id/null138/"
}

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	g_bLate = late;
	return APLRes_Success;
}

public void OnPluginStart()
{
	LoadTranslations("renderdistance.phrases.txt");
	LoadTranslations("clientprefs.phrases.txt");

	g_smEntityList = new StringMap();
	for (int i = 0; i < sizeof(entityList); i++)
		g_smEntityList.SetValue(entityList[i], true);

	RegConsoleCmd("sm_renderdistance", cmdRenderDistance);
	RegConsoleCmd("sm_render", cmdRenderDistance);
	RegConsoleCmd("+renderdistance", cmdBind);
	RegConsoleCmd("-renderdistance", cmdBind);

	hCookieEnabled = new Cookie("rendist_enabled", "Render Enable", CookieAccess_Public);
	hCookieBind = new Cookie("rendist_bind", "Render Bind Mode", CookieAccess_Public);
	hCookieDistance = new Cookie("rendist_distance", "Render Distance", CookieAccess_Public);
	hCookieRenderFire = new Cookie("rendist_renderfire", "Render Fire", CookieAccess_Public);

	SetCookieMenuItem(ShowRenderCookieHandler, 0, "Show Render Distance Settings");

	g_aEntities = new ArrayList();

	if (!g_bLate)
		return;

	// Entities and clients that were there before the plugin loaded
	char classname[64];
	int entity = -1;
	while ((entity = FindEntityByClassname(entity, "*")) != -1)
	{
		if (GetEntityClassname(entity, classname, sizeof(classname)))
			OnEntityCreated(entity, classname);
	}

	for (int client = 1; client <= MaxClients; client++)
	{
		if (!IsClientConnected(client))
			continue;

		iDistance[client] = 800;
		if (AreClientCookiesCached(client))
			OnClientCookiesCached(client);
	}
}

public void OnPluginEnd()
{
	// A menu still on screen when the plugin unloads is destroyed with the plugin handles,
	// which crashes SourceMod 1.13: close them while the plugin is still running
	for (int client = 1; client <= MaxClients; client++)
	{
		if (g_hClientMenu[client] != null)
			g_hClientMenu[client].Cancel();
	}
}

public void OnMapEnd()
{
	// The entities of this map are going away with their hooks
	g_aEntities.Clear();
	bHooked = iHookUsers > 0;
}

public void OnClientAuthorized(int client, const char[] auth)
{
	bEnabled[client] = false;
	bBind[client] = false;
	bHolding[client] = false;
	bDontRenderFire[client] = false;
	iDistance[client] = 800;
	UpdateHookUser(client);
}

public void OnClientDisconnect(int client)
{
	bEnabled[client] = false;
	bBind[client] = false;
	bHolding[client] = false;
	bDontRenderFire[client] = false;
	UpdateHookUser(client);
}

public void OnClientCookiesCached(int client)
{
	// Get() copies at most sizeof(buffer) - 1 characters: a 4 char buffer turned 1200 into 120
	char buffer[16];

	hCookieEnabled.Get(client, buffer, sizeof(buffer));
	bEnabled[client] = view_as<bool>(StringToInt(buffer));

	hCookieBind.Get(client, buffer, sizeof(buffer));
	bBind[client] = view_as<bool>(StringToInt(buffer));

	// The cookie is public, players can set any value with sm_cookies
	hCookieDistance.Get(client, buffer, sizeof(buffer));
	int distance = StringToInt(buffer);
	if (distance < DISTANCE_MIN)
		distance = DISTANCE_MIN;
	else if (distance > DISTANCE_MAX)
		distance = DISTANCE_MAX;
	iDistance[client] = distance;

	hCookieRenderFire.Get(client, buffer, sizeof(buffer));
	bDontRenderFire[client] = view_as<bool>(StringToInt(buffer));

	UpdateHookUser(client);
}

// DoTransmit changes nothing for a client unless this is true
static bool NeedsHook(int client)
{
	if (!IsClientConnected(client))
		return false;

	if (bDontRenderFire[client])
		return true;

	return !IsFakeClient(client) && bEnabled[client] && (!bBind[client] || bHolding[client]);
}

// Call after any change of the client settings: hooks every entity when the first
// client needs it, unhooks them all a bit after the last one stops
void UpdateHookUser(int client)
{
	if (client < 1 || client > MaxClients)
		return;

	bool bNeed = NeedsHook(client);
	if (bNeed == bNeedHook[client])
		return;

	bNeedHook[client] = bNeed;
	iHookUsers += bNeed ? 1 : -1;

	if (iHookUsers > 0 && !bHooked)
	{
		SetEntitiesHooked(true);
	}
	else if (iHookUsers == 0 && bHooked && !bUnhookPending)
	{
		bUnhookPending = true;
		CreateTimer(UNHOOK_DELAY, Timer_Unhook);
	}
}

public Action Timer_Unhook(Handle timer)
{
	bUnhookPending = false;

	if (iHookUsers == 0 && bHooked)
		SetEntitiesHooked(false);

	return Plugin_Stop;
}

void SetEntitiesHooked(bool hook)
{
	bHooked = hook;

	for (int i = g_aEntities.Length - 1; i >= 0; i--)
	{
		int entity = EntRefToEntIndex(g_aEntities.Get(i));
		if (entity == INVALID_ENT_REFERENCE)
		{
			g_aEntities.Erase(i);
			continue;
		}

		if (hook)
			SDKHook(entity, SDKHook_SetTransmit, DoTransmit);
		else
			SDKUnhook(entity, SDKHook_SetTransmit, DoTransmit);
	}
}

public void ShowRenderCookieHandler(int client, CookieMenuAction action, any info, char[] buffer, int maxlen)
{
	switch (action)
	{
		case CookieMenuAction_SelectOption:
			ShowRenderMenu(client);
	}
}

public Action cmdRenderDistance(int client, int args)
{
	ShowRenderMenu(client);

	return Plugin_Handled;
}

public Action cmdBind(int client, int args)
{
	char prefix[4];
	GetCmdArg(0, prefix, 4);
	bHolding[client] = prefix[0] == '+';

	// Auto enable/disable if using bind
	if (bHolding[client] != bEnabled[client])
		bEnabled[client] = bHolding[client];

	UpdateHookUser(client);

	char sEnabled[64], sDisabled[64];
	FormatEx(sEnabled, sizeof(sEnabled), "{green}%T{default}", "Enabled", client);
	FormatEx(sDisabled, sizeof(sDisabled), "{red}%T{default}", "Disabled", client);
	CPrintToChat(client, "[%T] %s", "Render Distance", client, bHolding[client] ? sEnabled : sDisabled);
	
	return Plugin_Handled;
}
	
void ShowRenderMenu(int client)
{
	Menu menu = new Menu(MenuHandlerRender);

	menu.SetTitle("[%T] %T", "Render Distance", client, "Client Settings", client);
	
	char buffer[64];

	FormatEx(buffer, sizeof(buffer), "%T [%s]", "Enabled", client, bEnabled[client] ? "X" : "-");
	menu.AddItem("1", buffer);

	FormatEx(buffer, sizeof(buffer), "%T [%s]", "Bind Mode", client, bBind[client] ? "X" : "-");
	menu.AddItem("2", buffer);

	FormatEx(buffer, sizeof(buffer), "%T [%s]", "Dont Render Fire", client, bDontRenderFire[client] ? "X" : "-");
	menu.AddItem("3", buffer);

	FormatEx(buffer, sizeof(buffer), "%T: %d", "Distance", client, iDistance[client]);
	menu.AddItem("4", buffer);

	if (menu.Display(client, MENU_TIME_FOREVER))
		g_hClientMenu[client] = menu;
}

void ShowDistanceMenu(int client)
{
	Menu menu = new Menu(MenuHandlerDistance);

	char buffer[64];
	FormatEx(buffer, sizeof(buffer), "%T: %d", "Distance", client, iDistance[client]);
	menu.SetTitle(buffer);

	menu.AddItem("800", "800");
	menu.AddItem("1200", "1200");
	menu.AddItem("1600", "1600");
	menu.AddItem("2000", "2000");
	menu.AddItem("2400", "2400");
	menu.AddItem("2800", "2800");
	menu.AddItem("3200", "3200");
	menu.AddItem("3600", "3600");
	menu.AddItem("4000", "4000");

	if (menu.Display(client, MENU_TIME_FOREVER))
		g_hClientMenu[client] = menu;
}

void DeleteClientMenu(Menu menu)
{
	for (int client = 1; client <= MaxClients; client++)
	{
		if (g_hClientMenu[client] == menu)
			g_hClientMenu[client] = null;
	}

	delete menu;
}

int MenuHandlerRender(Menu menu, MenuAction action, int client, int choice)
{
	if(action == MenuAction_Select)
	{
		choice++;
		char sEnabled[64], sDisabled[64];
		FormatEx(sEnabled, sizeof(sEnabled), "{green}%T{default}", "Enabled", client);
		FormatEx(sDisabled, sizeof(sDisabled), "{red}%T{default}", "Disabled", client);
		
		switch(choice)
		{
			case 1:
			{
				bEnabled[client] = !bEnabled[client];
				CPrintToChat(client, "%T %s", "Render Distance", client, bEnabled[client] ? sEnabled : sDisabled);
				hCookieEnabled.Set(client, bEnabled[client] ? "1" : "0");
				UpdateHookUser(client);
			}
			case 2:
			{
				bBind[client] = !bBind[client];
				char sBindUsage[64], sUsageText[96];
				FormatEx(sBindUsage, sizeof(sBindUsage), "%T", "Bind Usage", client);
				FormatEx(sUsageText, sizeof(sUsageText), "%s %s", sEnabled, sBindUsage);
				CPrintToChat(client, "%T: %s", "Bind Mode", client, bBind[client] ? sUsageText : sDisabled);
				hCookieBind.Set(client, bBind[client] ? "1" : "0");
				UpdateHookUser(client);
			}
			case 3:
			{
				bDontRenderFire[client] = !bDontRenderFire[client];
				CPrintToChat(client, "%T: %s", "Dont Render Fire", client, bDontRenderFire[client] ? sEnabled : sDisabled);
				hCookieRenderFire.Set(client, bDontRenderFire[client] ? "1" : "0");
				UpdateHookUser(client);
			}
			case 4:
			{
				ShowDistanceMenu(client);
			}
		}
		if (choice != 4)
			ShowRenderMenu(client);
	}
	if (action == MenuAction_End)
	{
		DeleteClientMenu(menu);
	}

	return 0;
}

int MenuHandlerDistance(Menu menu, MenuAction action, int client, int choice)
{
	switch(action)
	{
		case MenuAction_Select:
		{
			char menuItem[6];
			menu.GetItem(choice, menuItem, sizeof(menuItem));
		
			iDistance[client] = StringToInt(menuItem);
			ShowDistanceMenu(client);
			char value[6];
			FormatEx(value, sizeof(value), "%d", iDistance[client]);
			hCookieDistance.Set(client, value);
		}
		case MenuAction_Cancel:
		{
			// Back to the main menu only when the player leaves this one, not when
			// another menu or the plugin unload takes it off the screen
			if (choice == MenuCancel_Exit)
				ShowRenderMenu(client);
		}
		case MenuAction_End:
		{
			DeleteClientMenu(menu);
		}
	}

	return 0;
}

public void OnEntityCreated(int entity, const char[] classname)
{
	bool hook = false;

	if (!strcmp(classname, "entityflame"))
	{
		iFlameEntity = EntIndexToEntRef(entity);
		hook = true;
	}
	else if (!strncmp(classname, "prop_", 5))
	{
		hook = true;
	}
	else
	{
		bool bListed;
		hook = g_smEntityList.GetValue(classname, bListed);
	}

	if (!hook)
		return;

	g_aEntities.Push(EntityToRef(entity));

	if (bHooked)
		SDKHook(entity, SDKHook_SetTransmit, DoTransmit);
}

public void OnEntityDestroyed(int entity)
{
	if (!g_aEntities.Length)
		return;

	int index = g_aEntities.FindValue(EntityToRef(entity));
	if (index != -1)
		g_aEntities.Erase(index);
}

// The entity forwards and FindEntityByClassname() give non-networked entities
// as references already, which EntIndexToEntRef() does not take
static int EntityToRef(int entity)
{
	return entity < 0 ? entity : EntIndexToEntRef(entity);
}

public Action DoTransmit(int entity, int client)
{
	if (bDontRenderFire[client] && entity == EntRefToEntIndex(iFlameEntity))
		return Plugin_Handled;
	
	if (IsFakeClient(client) || !bEnabled[client] || (bBind[client] && !bHolding[client]))
		return Plugin_Continue;
	
	if (GetEdictFlags(entity) & FL_EDICT_ALWAYS)
	{
		SetEdictFlags(entity, (GetEdictFlags(entity) ^ FL_EDICT_ALWAYS));
	}
	
	static float vec[3];
	GetClientAbsOrigin(client, vec);

	return IsEntityInSphere(entity, vec, float(iDistance[client])) ? Plugin_Continue : Plugin_Handled;
}

// The test CGlobalEntityList::FindEntityInSphere() runs on each entity, run on this entity only.
// Looping over FindEntityInSphere() until it returned this entity walked the whole entity list
// for every entity and every client, on every tick.
// The sphere center goes into the entity collision space (CCollisionProperty::WorldToCollisionSpace),
// then gets tested against the entity bounds (IsBoxIntersectingSphere).
static bool IsEntityInSphere(int entity, const float vecCenter[3], float radius)
{
	float vecOrigin[3], vecMins[3], vecMaxs[3], vecRel[3];
	GetEntPropVector(entity, Prop_Data, "m_vecAbsOrigin", vecOrigin);
	GetEntPropVector(entity, Prop_Data, "m_vecMins", vecMins);
	GetEntPropVector(entity, Prop_Data, "m_vecMaxs", vecMaxs);
	SubtractVectors(vecCenter, vecOrigin, vecRel);

	// The bounds turn with the entity, unless they are world aligned (CCollisionProperty::IsBoundsDefinedInEntitySpace)
	int iSolidType = GetEntProp(entity, Prop_Data, "m_nSolidType");
	if (iSolidType != SOLID_NONE && iSolidType != SOLID_BBOX && !(GetEntProp(entity, Prop_Data, "m_usSolidFlags") & FSOLID_FORCE_WORLD_ALIGNED))
	{
		float vecAngles[3];
		GetEntPropVector(entity, Prop_Data, "m_angAbsRotation", vecAngles);

		if (vecAngles[0] != 0.0 || vecAngles[1] != 0.0 || vecAngles[2] != 0.0)
		{
			float vecFwd[3], vecRight[3], vecUp[3], vecWorld[3];
			GetAngleVectors(vecAngles, vecFwd, vecRight, vecUp);
			vecWorld = vecRel;

			// Inverse rotation: the matrix columns are forward, left (-right) and up
			vecRel[0] = GetVectorDotProduct(vecWorld, vecFwd);
			vecRel[1] = -GetVectorDotProduct(vecWorld, vecRight);
			vecRel[2] = GetVectorDotProduct(vecWorld, vecUp);
		}
	}

	float fDistSq = 0.0;
	for (int i = 0; i < 3; i++)
	{
		float fDelta;
		if (vecRel[i] < vecMins[i])
			fDelta = vecRel[i] - vecMins[i];
		else if (vecRel[i] > vecMaxs[i])
			fDelta = vecMaxs[i] - vecRel[i];
		else
			continue;

		fDistSq += fDelta * fDelta;
	}

	return fDistSq < radius * radius;
}
