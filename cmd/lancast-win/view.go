//go:build windows

package main

import (
	"fmt"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/plugins/updater"
	st "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lancast/locales"
)

var (
	rootStyle     = st.Of(st.Width(st.Fill), st.Height(st.Fill), st.Padding(22, 22, 14, 22), st.Gap(12), st.Background(st.Palette.Background))
	headerTitle   = st.Of(st.FontSize(26), st.FontWeight(st.Bold))
	subtitleStyle = st.Of(st.FontSize(12.5), st.TextColor(st.Palette.TextMuted))
	sectionTitle  = st.Of(st.FontSize(15), st.FontWeight(st.Semibold))
	muted         = st.Of(st.FontSize(12), st.TextColor(st.Palette.TextMuted))
	small         = st.Of(st.FontSize(11.5), st.TextColor(st.Palette.TextMuted))
	card          = st.Of(st.Width(st.Fill), st.Padding(16), st.Gap(10), st.Radius(12), st.Background(st.Palette.Surface), st.BorderWidth(1), st.BorderColor(st.Palette.Border))
	fieldLabel    = st.Of(st.FontSize(12), st.TextColor(st.Palette.TextMuted))
	statusHeadingStyle = st.Of(st.FontSize(17), st.FontWeight(st.Semibold))
	pinStyle      = st.Of(st.Font("Consolas"), st.FontSize(26), st.FontWeight(st.Bold), st.LetterSpacing(3))
	errorStyle    = st.Of(st.FontSize(12), st.TextColor(st.Palette.Danger))
	infoLabel     = st.Of(st.Width(96), st.FontSize(12), st.TextColor(st.Palette.TextMuted))
	infoValue     = st.Of(st.FontSize(13.5), st.FontWeight(st.Medium))
	toggleTitle   = st.Of(st.FontSize(13.5), st.FontWeight(st.Medium))
	toggleHint    = st.Of(st.FontSize(11.5), st.TextColor(st.Palette.TextMuted))
)

func statusColor(state string) st.Color {
	switch state {
	case "streaming":
		return st.Palette.Success
	case "pairing":
		return st.Palette.Warning
	case "waiting", "starting":
		return st.Palette.Accent
	case "error":
		return st.Palette.Danger
	default:
		return st.Palette.TextMuted
	}
}

func statusHeading(v statusView) string {
	switch v.State {
	case "streaming":
		return locales.StatusStreaming(v.PeerName)
	case "pairing":
		return locales.StatusPairing(v.PeerName)
	case "waiting":
		return locales.StatusWaiting()
	case "starting":
		return locales.StatusStarting()
	case "error":
		return locales.StatusError(v.Error)
	default:
		return locales.StatusStopped()
	}
}

func statusDetail(v statusView) string {
	if v.State == "streaming" {
		dec := v.Decoder
		if dec == "" {
			dec = locales.DecoderPending()
		}
		return locales.StreamStats(fmt.Sprintf("%.1f", v.Fps), fmt.Sprintf("%.1f", v.Mbps), dec)
	}
	return fmt.Sprintf("TCP %d · UDP %d", v.TCPPort, v.UDPPort)
}

// amberThemes returns the app's light and dark themes with the LanCast amber
// accent instead of MyGo's default blue.
func amberThemes() (*ui.Theme, *ui.Theme) {
	light := *ui.LightTheme()
	dark := *ui.DarkTheme()
	light.Accent = st.Hex("#B45309")
	light.AccentHover = st.Hex("#9A4408")
	light.AccentPressed = st.Hex("#7E3707")
	light.AccentText = st.Hex("#FFFFFF")
	light.Focus = st.Hex("#B45309")
	dark.Accent = st.Hex("#FFB04D")
	dark.AccentHover = st.Hex("#FFC06E")
	dark.AccentPressed = st.Hex("#E89A3A")
	dark.AccentText = st.Hex("#1A1208")
	dark.Focus = st.Hex("#FFB04D")
	return &light, &dark
}

// view makes the native UI of the main window. It runs once when the window
// opens; every changing value below is a signal binding.
func (sh *shell) view() {
	sh.ctx = ui.Current()
	sh.ctx.SetThemes(amberThemes())
	ui.Watch(sh.startAtLogin.Get, sh.onStartAtLogin)
	ui.Column().Style(rootStyle).Children(func() {
		ui.Column().Style(st.Gap(1)).Children(func() {
			ui.Text("LanCast").Style(headerTitle)
			ui.Text(locales.AppSubtitle()).Style(subtitleStyle)
		})
		ui.ScrollView().Style(st.Grow(1), st.Width(st.Fill)).Children(func() {
			ui.Column().Style(st.Gap(12), st.Width(st.Fill), st.Padding(0, 4, 4, 0)).Children(func() {
				sh.statusCard()
				sh.guideCard()
				sh.settingsCard()
			})
		})
		ui.Row().Style(st.Gap(8), st.Align(st.Center)).Children(func() {
			ui.Text(locales.VersionLabel(mygo.App.Version())).Style(st.Of(small, st.Grow(1)))
			ui.Button(locales.CheckUpdates()).OnClick(updater.CheckForUpdates)
		})
	})
}

func (sh *shell) statusCard() {
	ui.Column().Style(card).Children(func() {
		ui.Text(locales.StatusLabel()).Style(fieldLabel)
		ui.Row().Style(st.Gap(12), st.Align(st.Center)).Children(func() {
			ui.Box().Style(
				st.Width(10), st.Height(10), st.Radius(999),
				st.Background(func() st.Color { return statusColor(sh.status.Get().State) }),
			)
			ui.Column().Style(st.Grow(1), st.Gap(2)).Children(func() {
				ui.Text(func() string { return statusHeading(sh.status.Get()) }).Style(statusHeadingStyle)
				ui.Text(func() string { return statusDetail(sh.status.Get()) }).Style(muted)
			})
			ui.Button(func() string {
				if sh.status.Get().Running {
					return locales.StopReceiving()
				}
				return locales.StartReceiving()
			}).OnClick(func() { sh.toggleKernel() })
		})
	})
}

func (sh *shell) guideCard() {
	ui.Column().Style(card).Children(func() {
		ui.Text(locales.GuideTitle()).Style(sectionTitle)
		ui.Text(locales.GuideBody()).Style(st.Of(st.FontSize(12.5), st.TextColor(st.Palette.TextMuted)))
		ui.Column().Style(st.Gap(6)).Children(func() {
			ui.Row().Style(st.Gap(12), st.Align(st.Baseline)).Children(func() {
				ui.Text(locales.DeviceNameLabel()).Style(infoLabel)
				ui.Text(func() string { return sh.status.Get().DeviceName }).Style(infoValue)
			})
			ui.Row().Style(st.Gap(12), st.Align(st.Baseline)).Children(func() {
				ui.Text(locales.LocalIPLabel()).Style(infoLabel)
				ui.Text(func() string { return sh.status.Get().LocalIP }).Style(infoValue)
			})
			ui.Row().Style(st.Gap(12), st.Align(st.Baseline)).Children(func() {
				ui.Text(locales.PinLabel()).Style(infoLabel)
				ui.Text(func() string { return sh.status.Get().Pin }).Style(pinStyle)
			})
		})
	})
}

func (sh *shell) settingsCard() {
	ui.Column().Style(card).Children(func() {
		ui.Text(locales.SettingsTitle()).Style(sectionTitle)
		ui.Row().Style(st.Gap(12), st.Align(st.End)).Children(func() {
			ui.Column().Style(st.Grow(1), st.Gap(4)).Children(func() {
				ui.Text(locales.TcpPortLabel()).Style(fieldLabel)
				ui.NumberInput(sh.tcpPort, 1024, 65535, 1).Label(locales.TcpPortLabel()).Style(st.Width(st.Fill))
			})
			ui.Column().Style(st.Grow(1), st.Gap(4)).Children(func() {
				ui.Text(locales.UdpPortLabel()).Style(fieldLabel)
				ui.NumberInput(sh.udpPort, 1024, 65535, 1).Label(locales.UdpPortLabel()).Style(st.Width(st.Fill))
			})
		})
		ui.Column().Style(st.Gap(4)).Children(func() {
			ui.Text(locales.PinLabel()).Style(fieldLabel)
			inp := ui.TextInput(sh.pin).Placeholder(locales.PinHint())
			inp.OnSubmit(sh.applySettings)
			inp.Label(locales.PinLabel())
			inp.Style(st.Width(st.Fill))
		})
		toggleRow(locales.FullscreenLabel(), locales.FullscreenHint(), sh.fullscreen)
		toggleRow(locales.StartAtLoginLabel(), locales.StartAtLoginHint(), sh.startAtLogin)
		ui.Text(locales.PortHint()).Style(small)
		ui.Show(func() bool { return sh.formError.Get() != "" }, func() {
			ui.Text(sh.formError).Style(errorStyle)
		})
		ui.Row().Style(st.Justify(st.End)).Children(func() {
			ui.PrimaryButton(locales.ApplyButton()).OnClick(sh.applySettings)
		})
	})
}

func toggleRow(title, hint string, sig *ui.Signal[bool]) {
	ui.Row().Style(st.Gap(12), st.Align(st.Center)).Children(func() {
		ui.Column().Style(st.Grow(1), st.Gap(1)).Children(func() {
			ui.Text(title).Style(toggleTitle)
			ui.Text(hint).Style(toggleHint)
		})
		ui.Switch(sig, "").Label(title)
	})
}
