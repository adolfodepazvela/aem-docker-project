# Reference notes: `../aem-docker`

Summary of the earlier reference repo and how this project differs from it.

## What the reference repo contains

| Path | What it is |
|---|---|
| `docker-compose.yaml` | Author + publish from `./sdk`, fixed host ports (9504/9505, debug 30316/30317), named repository volumes, logs bind-mounted to `./logs` |
| `sdk/Dockerfile` | `FROM ubuntu-oracle-jdk21`, copies a specific quickstart jar, `-unpack` commented out, `CMD java ... -jar aem-quickstart.jar -p $PORT -r $RUNMODE -v -nofork` |
| `aem-old/Dockerfile` | Same pattern for AEM 6.5 with `license.properties`, packages copied into `crx-quickstart/install/` |
| `oracle11/Dockerfile` | Oracle's official two-stage OL8 + Oracle JDK 11 Dockerfile (tarball, SHA-256 check, `alternatives`, `-Xshare:dump`) |
| `dispatcher/` | CentOS 7 + httpd + classic dispatcher module 4.3.6 downloaded at build, hand-written `dispatcher.any` pointing at `publisher:4503` |
| `logs/` | Committed AEM log files |

## Kept

- **Start command**: `java $JVM_OPTS $DEBUG_OPTS -jar aem-quickstart.jar -r <runmode> -p <port> -v -nofork`.
  `-nofork` keeps Java as PID 1 so Docker signals reach it; `-v` sends the log to stdout so
  `docker logs` / `./aemctl logs` work.
- **Volumes** on `crx-quickstart/repository` (and logs), so stop/start keeps content.
- **Package install via `crx-quickstart/install/`**, in alphabetical order (README of the reference
  repo documented the same ordering).
- **Oracle JDK install pattern** from `oracle11/Dockerfile`: unpack to `/usr/java/jdk-NN`, register
  binaries with `alternatives`, `java -Xshare:dump`, install `freetype fontconfig`.
- **Separate author and publish images with run mode as a build arg**.

## Changed, and why

| Reference | This project | Why |
|---|---|---|
| Ubuntu / CentOS 7 base | `oraclelinux:${OL_VERSION}` (8 default, 9 works) | Task requirement; CentOS 7 is EOL |
| Oracle JDK tarball only | RPM preferred (`dnf install`), tarball fallback | Task asks for the RPM; the JDKs available in this workspace are the Oracle tarballs `jdk-21.0.13.0.3_linux-{x64,aarch64}_bin.tar.gz`, so both are supported. Build fails if `java.vendor` is not Oracle |
| Hard-coded jar name in Dockerfile | `aemctl build` picks the highest SDK version in `sdk/` and extracts the jar | Upgrades without editing files |
| `-unpack` commented out | Unpack at build time | Faster first start (task requirement) |
| Packages baked into the image | Packages mounted at `/packages` and copied into `install/` by `start.sh` | One image for all environments; `--packages DIR` per environment |
| Root user | Non-root `aem` (uid 1000) | Task requirement / least privilege |
| JDWP `address=30303` | `address=*:5005`, toggled with `AEM_DEBUG` | Java 9+ binds only to localhost without `*:`, so the old setting was unreachable from the host |
| No Java 21 module flags | Adobe's recommended `--add-opens` flags for the SDK on Java 17/21 | Avoids reflective-access errors |
| Fixed ports + fixed container names | Compose project per environment, slot-based ports, `aem-<name>-*` names | Several environments side by side |
| Classic dispatcher 4.3.6 downloaded from `download.macromedia.com` on CentOS 7 | The **AEMaaCS dispatcher image from the same SDK's dispatcher tools** (`adobe/aem-cs/dispatcher-publish:<ver>`, loaded from the tools' `lib/*.tar.gz`), flexible-mode config mounted from `dispatcher/src`, validated with the SDK `validate.sh` | Matches what Cloud Service runs; the reference approach was not cleaner for AEMaaCS, so it was not reused |
| `./logs` bind mount, logs committed to git | Named log volumes; `envs/`, logs, binaries git-ignored | Keeps the repo free of logs and licensed files |
| `license.properties` and jars committed / present in the tree | Never copied; `sdk/license.properties` read only if present (SDK does not need one) | Licensed material must not reach GitHub |

## Not copied

No jars, JDK archives, `license.properties`, packages (`acs-aem-commons`, `aem-service-pkg-6.5.20.0`,
groovy console, replication agents — these are AEM 6.5 packages anyway) or log files were copied.

## AEM Forms add-on: sources

The reference repo has no Forms setup. Sources used (checked 2026-11-04):

- **Native OS libraries**: Adobe Experience League, *Installing 32 bit version of shared libraries*
  <https://experienceleague.adobe.com/en/docs/experience-manager-learn/forms/adaptive-forms/installing-aem-form-on-linux>.
  Packages (64-bit first, then `.i686`): expat, fontconfig, freetype, glibc, libcurl, libICE, libicu (both),
  libSM, libuuid, libX11, libXau, libxcb, libXext, libXinerama, libXrandr, libXrender, nss-softokn-freebl, zlib.
  Symlinks: `/usr/lib/libcurl.so`, `/usr/lib/libcrypto.so`, `/usr/lib/libssl.so` → newest 32-bit versions.
  The page dates from 2020 and shows example versions (`libcrypto.so.1.1.1c`); `forms-native.sh`
  resolves the newest installed file instead (OL8: `1.1.1k`, OL9: `3.x`). Verified that all packages
  install on `oraclelinux:8` and `oraclelinux:9` for x86_64. `openssl-libs` is added explicitly because
  the libcrypto/libssl symlinks need its i686 build; DejaVu fonts are added so rendering has fonts.
- **Install of the `.far`**: *Set up local development environment for AEM Forms*
  <https://experienceleague.adobe.com/en/docs/experience-manager-cloud-service/content/forms/setup-configure-migrate/setup-local-development-environment>:
  put `aem-forms-addon-<version>.far` in `crx-quickstart/install` and (re)start AEM; use the add-on
  that matches the SDK. That page does not list Linux native libraries (hence the source above).
- On aarch64 there is no i686 multilib, so only the 64-bit libraries are installed (warning at build).

## Differences from the task document (and why)

- **Oracle JDK source**: the task says "official RPM". RPMs are supported and preferred, but the
  Oracle JDK files provided here are tarballs, so tarballs are accepted too. If no local file is found,
  `aemctl build` tries Oracle's public download URL (works only for NFTC-licensed versions).
- **SELinux label**: the task says `:Z`. The generated compose file uses `:z` (shared) for
  `packages/` and `dispatcher/src`, because the same host folder is mounted by several
  environments and `:Z` (private) would relabel it for one container only, breaking the others.
- **Dispatcher health**: the dispatcher is "ready" when it answers HTTP without a 5xx through the
  environment network (checked from the publish container), because the SDK default filters deny
  most paths and a 404 is a valid "up" answer.
- **Forms images**: the task says to copy the `.far` into `install/` at image build time *and* to support
  `create --no-forms`. Both are met by building two variants from one Dockerfile: `aem-sdk-<rm>:<sdk>`
  (plain) and `aem-sdk-<rm>:<sdk>-forms`; they share all heavy layers.
- **Forms version match**: "matches the SDK" is implemented as the same release id (last 6 digits, e.g.
  `261000` = 2026.10), because the add-on build numbers are unrelated to the SDK build numbers.
- **Admin credentials**: the SDK default `admin/admin` is kept (and written to `envs/<name>/.env`),
  since quickstart has no supported, stable way to set another password on the SDK's first start.

## AEM 6.5 / AEM 6.5 LTS support (added later)

Decisions (agreed with the project owner):
- **Drop folders** `aem65/` and `aemlts/` (not `sdk/`): service packs and Forms add-ons of 6.5 and LTS
  use the same package names, so separate folders avoid guessing. Zips are classified by
  `META-INF/vault/properties.xml` (`aem-service-pkg`, `adobe-aemfd-linux-pkg`), not by file name.
- **Service pack and Forms baked into the image** (`docker/aem/Dockerfile.classic`, `docker/aem/bake.sh`)
  instead of installing on each environment's first start: the install takes long and needs restarts,
  so it is done once per build. AEM runs in a normal container that is then `docker commit`ed (a first
  version ran it inside `docker build`, where AEM's logs could not be inspected). The zips are bind-mounted read-only, so they do not add image layers.
- After a package install the bake waits for the bundle counts to settle, restarts AEM, and only then
  requires all bundles active; if some stay inactive it fails and prints Felix's unresolved requirements.
- The build checks the quickstart jar's manifest and refuses an AEM SDK jar renamed to look like 6.5
  (found in practice: a 2023.4 SDK named `AEM_6.5_Quickstart.jar` - SP23's updater bundle could not
  resolve `org.apache.sling.installer.api` because the SDK's API regions hide it).
- **Dispatcher**: 6.5/LTS environments reuse the SDK's AEMaaCS dispatcher image and `dispatcher/src`.

Sources:
- Java: AEM 6.5 service packs run on Java 8/11 (Oracle JDK 11 used here); AEM 6.5 LTS needs Oracle
  Java 17/21 — [6.5 LTS in-place upgrade](https://experienceleague.adobe.com/en/docs/experience-manager-65-lts/content/implementing/deploying/upgrading/in-place-upgrade).
- Forms add-on mandatory post-install steps (deserialization firewall allowlist `sun.util.calendar`;
  `sling.bootdelegation.class.com.rsa.jsafe.provider.JsafeJCE=com.rsa.*`; wait until the log is stable
  before restarting) — [Install and configure AEM Forms on OSGi (6.5)](https://experienceleague.adobe.com/en/docs/experience-manager-65/content/forms/install-aem-forms/osgi-installation/installing-configuring-aem-forms-osgi).
- BouncyCastle boot delegation (`sling.bootdelegation.class.org.bouncycastle...=org.bouncycastle.*`) —
  [AEM Forms 6.5 LTS KB ka-34137](https://experienceleague.adobe.com/en/docs/experience-cloud-kcs/kbarticles/ka-34137).
- The Forms add-on package metadata names the service pack it requires (e.g. 6.0.1360 →
  `aem-service-pkg:6.5.23.0`); the build compares it with the service pack in the folder.
- `-Djdk.util.zip.disableZip64ExtraFieldValidation=true` is added to the JVM options: AEM 6.5 package
  installs fail on JDK 11.0.20+ without it (Adobe KB); harmless on the SDK and LTS.
