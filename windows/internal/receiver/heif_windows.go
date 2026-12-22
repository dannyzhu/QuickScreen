package receiver

import (
	"bytes"
	"image"
	"image/png"
	"runtime"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

// WIC uses the installed HEIF extension. Normalize once at import so the
// slideshow, settings previews and offline cache share the same SDR pixels.
type wicObject struct{ vtable *[14]uintptr }

func (o *wicObject) release() { syscall.SyscallN(o.vtable[2], uintptr(unsafe.Pointer(o))) }
func wicImage(b []byte) ([]byte, error) {
	if len(b) == 0 || len(b) > 24<<20 {
		return nil, errInvalid
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	ole := windows.NewLazySystemDLL("ole32.dll")
	hr, _, _ := ole.NewProc("CoInitializeEx").Call(0, 0)
	if int32(hr) < 0 {
		return nil, errInvalid
	}
	defer windows.CoUninitialize()
	stream, _, _ := windows.NewLazySystemDLL("shlwapi.dll").NewProc("SHCreateMemStream").Call(uintptr(unsafe.Pointer(&b[0])), uintptr(len(b)))
	if stream == 0 {
		return nil, errInvalid
	}
	// SHCreateMemStream returns IStream. Release it via IUnknown.
	var src *wicObject
	*(*uintptr)(unsafe.Pointer(&src)) = stream
	defer src.release()
	clsid, _ := windows.GUIDFromString("{cacaf262-9370-4615-a13b-9f5539da4c0a}")
	iid, _ := windows.GUIDFromString("{ec5ec8a9-c395-4314-9c77-54d7a935ff70}")
	rgba, _ := windows.GUIDFromString("{f5c7ad2d-6a8d-43dd-a7a8-a29935261ae9}")
	var factory, decoder, frame, source *wicObject
	hr, _, _ = ole.NewProc("CoCreateInstance").Call(uintptr(unsafe.Pointer(&clsid)), 0, 1, uintptr(unsafe.Pointer(&iid)), uintptr(unsafe.Pointer(&factory)))
	if int32(hr) < 0 {
		return nil, errInvalid
	}
	defer factory.release()
	// IWICImagingFactory::CreateDecoderFromStream
	hr, _, _ = syscall.SyscallN(factory.vtable[4], uintptr(unsafe.Pointer(factory)), stream, 0, 0, uintptr(unsafe.Pointer(&decoder)))
	if int32(hr) < 0 {
		return nil, errInvalid
	}
	defer decoder.release()
	// IWICBitmapDecoder::GetFrame
	hr, _, _ = syscall.SyscallN(decoder.vtable[13], uintptr(unsafe.Pointer(decoder)), 0, uintptr(unsafe.Pointer(&frame)))
	if int32(hr) < 0 {
		return nil, errInvalid
	}
	defer frame.release()
	var w, h uint32
	hr, _, _ = syscall.SyscallN(frame.vtable[3], uintptr(unsafe.Pointer(frame)), uintptr(unsafe.Pointer(&w)), uintptr(unsafe.Pointer(&h)))
	if int32(hr) < 0 || w == 0 || h == 0 || w > 16384 || h > 16384 || w*h > 50000000 {
		return nil, errInvalid
	}
	hr, _, _ = windows.NewLazySystemDLL("windowscodecs.dll").NewProc("WICConvertBitmapSource").Call(uintptr(unsafe.Pointer(&rgba)), uintptr(unsafe.Pointer(frame)), uintptr(unsafe.Pointer(&source)))
	if int32(hr) < 0 {
		return nil, errInvalid
	}
	defer source.release()
	img := image.NewNRGBA(image.Rect(0, 0, int(w), int(h)))
	// IWICBitmapSource::CopyPixels
	hr, _, _ = syscall.SyscallN(source.vtable[7], uintptr(unsafe.Pointer(source)), 0, uintptr(img.Stride), uintptr(len(img.Pix)), uintptr(unsafe.Pointer(&img.Pix[0])))
	if int32(hr) < 0 {
		return nil, errInvalid
	}
	var out bytes.Buffer
	err := png.Encode(&out, img)
	return out.Bytes(), err
}
