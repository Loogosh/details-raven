# Details! + DetailsHDB + RavenThreat for Raven

Package: stock **Details!** (plugins incl. TinyThreat) + **!RavenThreat** + **DetailsHDB** · Interface **11402** · release **v1.3**

## About

Upstream Details for RavenCraft 1.14.2, plus **!RavenThreat** CLEU threat feed for TinyThreat, plus the optional **DetailsHDB** archive for closed combat segments. DetailsHDB keeps only the last closed fight in RAM and stores older fights as SQL rows (actors, spells, deaths) in `CustomData\RavenHistory.db`; archived segments are loaded on demand.

TinyThreat uses `Interface: 11402` (including `Details_TinyThreat-Classic.toc`) so it does not show **Out of date**.

## DetailsHDB and DLL dependency

DetailsHDB is part of Details (`Details/DetailsHDB.lua` and `Details/DetailsHDBStore.lua`, loaded by the Details TOC) and is optional.

- The archive needs a working `HearthDBGate` (**HearthDB.dll**, one of the DLLs in the RavenEra distribution) and a LibStub provider of **LibRavenDB-1.0** (for example `ElvUI_Libraries`, `aux-addon_off`, `RavenItemDB` or `NovaInstanceTracker`). **`RavenEra.dll` itself is not required for DetailsHDB.**
- `HearthDB.dll` is independent of the RavenEra gate. It is loaded through `version.dll` and `SlotPrep.dll`, which also let it claim its script slot.
- If `HearthDBGate` or `LibRavenDB-1.0` is missing, DetailsHDB is a no-op: no archive menu entries are shown and Details keeps its stock SavedVariables history, without an error.
- `!RavenThreat` does not require a DLL for threat calculation. It only uses `RavenEraGate("AppendFile", ...)` for optional logging when that gate is available.

## Changes in v1.3

- Added **DetailsHDB**: closed combat segments are archived in HearthDB (`CustomData\RavenHistory.db`) as SQL rows; only the last closed fight stays in RAM.
- `Details_TinyThreat`: `UnitDetailedThreatSituation` is now resolved at call time, so the `!RavenThreat` 1.2 override is actually used.
- DetailsHDB dependencies are documented above; without them the addon works as stock Details.

## Status — not a final release

This is **not a finished, bug-free product**. Report problems via **Issue**.

## Install

Copy **all** folders from this package into `_classic_era_\Interface\AddOns` (keep the `!` in `!RavenThreat`), then `/reload`.

For the HDB archive, also install `HearthDB.dll` with the RavenEra loader DLLs and a `LibRavenDB-1.0` provider. Details, TinyThreat and `!RavenThreat` work without them; only the archived-segment feature is disabled.
