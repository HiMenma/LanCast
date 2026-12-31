// MyGo configuration for the LanCast Windows app (native UI + tray).
// Evaluated by `go tool mygo ...` with Node 22.6+ or Bun.
import { existsSync } from "node:fs";

// Authenticode code signing: put the .pfx at certs/code-signing.pfx
// (git-ignored) and set MYGO_WINDOWS_CERTIFICATE_PASSWORD. MyGo then signs the
// app exe, the bundled receiver.exe resource, the installer and the
// uninstaller. Without the file, builds are unsigned.
const cert = process.env.LANCAST_WINDOWS_CERT ?? "certs/code-signing.pfx";

export default {
  name: "LanCast",
  slug: "lancast",
  identifier: "dev.menmapro.LanCast",
  version: "1.0.0",
  copyright: "© 2026 LanCast contributors. MIT License.",
  publisher: "LanCast contributors",
  main: "./cmd/lancast-win",
  out: "build/mygo",
  icon: "resources/icon.png",
  resourcesExclude: [
    "icon.svg",
    "icon-dev.svg",
    "icon-dev.png",
    "tray-icon.svg",
    "tray-color.svg",
    "tray-color-dev.svg",
    "icon.png",
  ],
  i18n: { dir: "locales", source: "en" },
  // Signed auto-updates. The public key comes from `go tool mygo keygen`
  // (the private key stays outside the repo; export MYGO_UPDATER_PRIVATE_KEY
  // when building release files). Replace the URL with the HTTPS directory
  // that hosts the update manifests and archives.
  updates: {
    publicKey: "TKJr+8JOGE/EANvBXrhAp7P3iFlzIPNZyXr8XGFft/s=",
    url: "https://updates.example.com/lancast",
  },
  windows: {
    icon: "art/app.ico",
    displayName: "LanCast",
    installDirName: "LanCast",
    installerInclude: "installer/installer.nsh",
    ...(existsSync(cert) ? { certificate: cert } : {}),
  },
};
