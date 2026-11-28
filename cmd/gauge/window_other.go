//go:build !darwin || !cgo || purego

package main

import (
	"time"

	"github.com/wailsapp/wails/v3/pkg/application"
)

func attachPopoverWebViewConfig(_ *application.App, _ *application.WebviewWindow) func() {
	return func() {}
}

func presentPopover(tray *application.SystemTray, popover *application.WebviewWindow, _ func(), _ time.Duration) {
	if tray == nil || popover == nil {
		return
	}
	application.InvokeAsync(func() {
		tray.ShowWindow()
		popover.Focus()
	})
}
