#+build windows
package editor

import win "core:sys/windows"

import d3d11 "vendor:directx/d3d11"
import dxgi "vendor:directx/dxgi"

import sdl "../vendor/sdl3"
import "gfx"


// Whether renderer_driver_works can check a driver
renderer_driver_probed :: proc(driver: string) -> bool {
	return driver == "direct3d11"
}


// Whether a renderer with `driver` could be made now, without a window: a
// Direct3D 11 device on the default adapter as SDL's renderer asks for one (its
// flags, feature level 11 at least). Any thread
renderer_driver_works :: proc(driver: string) -> bool {
	if driver != "direct3d11" do return false

	levels := [2]d3d11.FEATURE_LEVEL{._11_1, ._11_0}
	device: ^d3d11.IDevice
	result := d3d11.CreateDevice(
		nil,
		.HARDWARE,
		nil,
		{.BGRA_SUPPORT, .SINGLETHREADED},
		&levels[0],
		len(levels),
		d3d11.SDK_VERSION,
		&device,
		nil,
		nil,
	)
	if win.FAILED(result) do return false

	device->Release()
	return true
}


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
