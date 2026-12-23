# CARE Radiology — DICOM Enabler

[![Build CARE DICOM Enabler](https://github.com/care-ecosystem/care_radiology_dicom_enabler/actions/workflows/build.yml/badge.svg?branch=main)](https://github.com/care-ecosystem/care_radiology_dicom_enabler/actions/workflows/build.yml)

Three lightweight Windows services installed inside the hospital network that bridges DICOM imaging devices (X-ray, CT, MRI, Ultrasound) and CARE HMIS. It pulls the day's worklist down to the modality and pushes acquired images up to CARE — no retyping at the console, no studies stranded on a workstation.

| Service | Role | Listens on |
| --- | --- | --- |
| `CARE_MWL_Service` | Modality Worklist SCP — answers the device's "who is scheduled?" (C-FIND) | AE `MODALITYSCP`, port 2008 |
| `CARE_StoreSCP_Service` | Receives images pushed by the device (C-STORE) into `./SCP` | AE `STORAGESCP`, port 2007 |
| `CARE_SCU_Service` | Polls `./SCP` and uploads new files to CARE | — (outbound HTTPS) |

Flow: CARE order → device worklist query → acquire → C-STORE → `./SCP` → upload to CARE → study visible on the service request.

## Download and use

1. Install **MySQL** (root password `care`, or note your own).
2. Download the ZIP from the [Releases page](https://github.com/care-ecosystem/care_radiology_dicom_enabler/releases) and extract it (right-click → **Properties** → **Unblock** first if Windows marks it blocked).
3. Create two empty folders next to the EXE: `SCP` and `FAILED_SCP`.
4. Run `scripts\Initializer.bat` **as administrator** to configure the CARE server and create the local database. It first connects to MySQL (asking for the password if `care` is not accepted), then asks for the **CARE server URL** (one already set is shown and you can keep or change it) and the **CARE API token** (static API key; one already set is never shown, only offered for replacement). Both must be entered when not set. Then, when asked, paste the facility's **CARE service-account token** (input is hidden). It is stored encrypted for this machine only. To set or replace it later, use **Configuration** → **CARE Settings** → **Service Account Token** → **Submit** (or re-run the Initializer); the saved token is never shown again, only `********`. The same build works with any CARE server: re-run the Initializer at any time to change the URL or API token. When the URL changes, the local database still holds the previous server's data: after an automatic full backup, the Initializer asks whether to **clean** it (type the MySQL password to confirm), **keep** it, or **cancel** the change. It also asks this once for a database or backup from an older version, which does not record its server: choose **keep** if it is the same server. The Initializer stops the services before the backup and asks you to close the app; when it finishes, open the app and click **Start Services**.
5. Run `CARE_DICOM_Enabler.exe` **as administrator** → **Configuration** tab → select the **Facility** (the list shows the facilities the service-account token can access) and the **DICOM Enabler** → **Save**.
6. **Install Services**, then **Start Services**. Check the **Log** tab for errors.

Verify: all three services **Running** in `services.msc`, and ports 2007/2008 listening —
`netstat -ano | findstr LISTENING | findstr ":2008 :2007"`

Full step-by-step with screenshots, troubleshooting and DCMTK test commands: **[Setup Guide](https://egovhealthcare.atlassian.net/wiki/external/NjFjNTEwN2ExYWQwNDMwODg3OGI3MDJiMmMxZmJkMzU)**.

## Latest release

**[v0.0.2](https://github.com/care-ecosystem/care_radiology_dicom_enabler/releases/tag/v0.0.2)** (pre-release, staging) — asset `CARE_DICOM_Enabler-v0.0.2.zip`.
Debug builds can fetch the full worklist without device linkage ([#75](https://github.com/care-ecosystem/care_radiology_dicom_enabler/pull/75)) · [full changelog](https://github.com/care-ecosystem/care_radiology_dicom_enabler/compare/v0.0.1...v0.0.2).

Releases are cut by pushing a tag; the CARE server URL and static API key for that environment, when set, are baked into the build. Both are optional: without a URL the build ships with a blank one and `Initializer.bat` asks for it. `Initializer.bat` can change either on the machine:

```
git tag v0.0.3    && git push origin v0.0.3      # -> staging release
git tag jh-v1.0.0 && git push origin jh-v1.0.0   # -> built with the "jh" environment
```

> The baked static API key is readable in the `.exe.config` files inside a published ZIP. Treat it as rotatable.
> The CARE APIs the enabler calls today (worklist, modalities, DICOM upload, scan status) are authenticated with the facility's service-account token (`Authorization: Token <token>`). It is never baked into a build: the Initializer stores it in `care_config` (`care_service_token`), encrypted with Windows DPAPI for the machine, and the services decrypt it only when they make a call.

## Build from source

- Visual Studio 2019 or later, .NET Framework 4.7.2, run as Administrator
- `nuget restore CARE_DICOM_Enabler.sln` then build `CARE_DICOM_Enabler.sln` (fo-dicom, MySql.Data, Serilog, MaterialSkin.2 — see `packages.config`)
- CARE settings live in each service's `App.config` (server URL in `careBaseUrl` / `careBackendURL`, static API key in `careToken` / `staticAPIKey`), and `Initializer.bat` changes them in the built `.exe.config` files; the service-account token is set by `Initializer.bat` or the **Service Account Token** field in the Configuration tab; the UI's **Configuration** tab writes the rest to `cfg/common.cfg` and the `care_config` table

CI (`.github/workflows/build.yml`) builds on every push/PR to `main` and on tags, and can be run manually with overrides for build configuration, platform, CARE server URL/token, worklist from-date, refresh interval, upload retries and the scan-completed wait (`CARE_SCAN_COMPLETED_WAIT_SECONDS`, seconds after a study's last upload before COMPLETED is sent to CARE). Values resolve as: manual input → environment secret/var → workflow default → committed `App.config` (except the CARE server URL, which is left blank when not supplied).

## Know more

- [What the DICOM Enabler is and why](https://egovhealthcare.atlassian.net/wiki/external/NzVkNGIyYzg2NGUxNGZiYTg4NjU2ODNkNThhZDdiYzA)
- [Setup Guide](https://egovhealthcare.atlassian.net/wiki/external/NjFjNTEwN2ExYWQwNDMwODg3OGI3MDJiMmMxZmJkMzU) — install, verification, troubleshooting
