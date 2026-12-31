; LanCast Windows installer hooks (MyGo windows.installerInclude).
;
; The MyGo app bundles the standalone CLI receiver as a platform resource:
;   $INSTDIR\cli\receiver.exe  (app resource, replaced by auto-updates)
; customInstall copies it to $INSTDIR\receiver.exe so the CLI / e2e scripts
; (scripts/deploy-win.sh, scripts/stop-win.sh, make e2e-win) find it at the
; install root. Auto-updates do not re-run this macro, so the app itself
; syncs the fresh resource over $INSTDIR\receiver.exe on every launch.
;
; customUnInstall removes the copied CLI, the app data (preferences, identity,
; logs, stats) and the cache; MyGo's uninstaller removes the install folder,
; shortcuts, registry entries and the login item.

!macro customInstall
  CopyFiles /SILENT "$INSTDIR\cli\receiver.exe" "$INSTDIR\receiver.exe"
!macroend

!macro customUnInstall
  Delete "$INSTDIR\receiver.exe"
  Delete "$INSTDIR\cli\receiver.exe"
  RMDir /r "$APPDATA\LanCast"
  RMDir /r "$LOCALAPPDATA\LanCast"
!macroend
