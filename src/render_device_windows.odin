#+build windows
package editor

import win "core:sys/windows"

import dxgi "vendor:directx/dxgi"

import sdl "../vendor/sdl3"
import "gfx"


// The GPU a Direct3D 11 renderer draws on (temp), "" for other renderers
renderer_gpu :: proc() -> string {
	props := sdl.GetRendererProperties(gfx.renderer)
	device := (^win.IUnknown)(
		sdl.GetPointerProperty(props, sdl.PROP_RENDERER_D3D11_DEVICE_POINTER, nil),
	)
	if device == nil do return ""

	// The device's adapter
	dxgi_device: ^dxgi.IDevice
	if win.FAILED(device->QueryInterface(dxgi.IDevice_UUID, (^rawptr)(&dxgi_device))) {
		return ""
	}
	defer dxgi_device->Release()

	adapter: ^dxgi.IAdapter
	if win.FAILED(dxgi_device->GetAdapter(&adapter)) do return ""
	defer adapter->Release()

	// Its name
	desc: dxgi.ADAPTER_DESC
	if win.FAILED(adapter->GetDesc(&desc)) do return ""
	name, _ := win.wstring_to_utf8(cstring16(&desc.Description[0]), -1)
	return name
}
