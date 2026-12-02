# Ashen Blade (Soulstice Modpack)

Drop-in **RE-UE4SS (v3.0.1)** modpack for **Soulstice** (Steam Win64).

---

## Install

1. Download `Soulstice_Modpack_v1.0.0.zip` (all 4 mods) or any individual mod `.zip` from [Releases](https://github.com/Velgoh/ashen-blade-soulstice/releases/latest).
2. Extract the archive directly into your `Soulstice\Binaries\Win64\` folder (next to `Soulstice.exe`).
3. Launch *Soulstice* normally.

- **Disable individual mods**: set `<ModName> : 0` in `Soulstice\Binaries\Win64\Mods\mods.txt`.
- **Uninstall**: delete `dwmapi.dll`, `UE4SS.dll`, `UE4SS-settings.ini`, and `Mods\` from `Soulstice\Binaries\Win64\`.

---

## Included Mods

### Loader & Framework
- **RE-UE4SS v3.0.1** (`dwmapi.dll`, `UE4SS.dll`, `UE4SS-settings.ini`, `Mods/Keybinds/`, `Mods/shared/`)

### Gameplay & Quality of Life
- **AutoDash** (`Mods/AutoDash/`, log: `Mods/AutoDash/autodash.log`)
  - Triggers Briar's native Dash (`Dodge`) at the exact moment an enemy attack, projectile, energy beam, hazard, or radial blast connects, using `DePlayerAutoCombat` + `SimulateActionEvent` without artificial invincibility.
- **AutoWeaponSwitch** (`Mods/AutoWeaponSwitch/`, log: `Mods/AutoWeaponSwitch/auto_weapon_switch.log`)
  - Automatically switches Briar's equipped Secondary Weapon (`Hammer`, `Gauntlet`, `Crossbow`, `Whip`, `Punchdagger`, `ArmCannon`) against the current target using Soulstice's `DamageSourceTypeResistances` matrix (Shield -> Armor -> Body) while respecting unlocked weapons.
- **AutoPerfectCounter** (`Mods/AutoPerfectCounter/`, log: `Mods/AutoPerfectCounter/auto_perfect_counter.log`)
  - Configures `DeWitchCharacter` (`+0x2AA8` / `+0x2AAC`) so Lute triggers Perfect Counters (`bPerfectInput = true`) in both Frame-0 and FromEnd evaluation modes.
- **NoAssistScorePenalty** (`Mods/NoAssistScorePenalty/`, log: `Mods/NoAssistScorePenalty/no_assist_penalty.log`)
  - Disables Gameplay Assist score multipliers, rank caps, and saved `bUsedAssist` flags, and unlocks native Gameplay Assists (`Auto-Combat`, `Auto-Trance`, `Auto-Counter`, `Auto-Rapture Finishing`) on Chimera and Transcended difficulties.

---

## Verification

```bat
python scripts\verify.py
```

---

## Support

Glory to mankind.
