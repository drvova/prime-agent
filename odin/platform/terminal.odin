package platform

// How the terminal was found when the process looked after it.
Terminal_Repair :: enum {
	// It takes lines and shows what is typed, as a shell expects.
	Sound,
	// It did not, and does now.
	Repaired,
	// There is none, or it could not be set.
	Unavailable,
}

// What the clipboard holds of an image, each empty when it is not offered. The two
// bitmaps are read only without a `png`.
Clipboard_Image :: struct {
	// A PNG file's bytes.
	png:            []byte,
	// A bitmap with a `BITMAPV5HEADER`, which may be transparent.
	bitmap_v5:      []byte,
	// A bitmap with a `BITMAPINFOHEADER`, for a reader the other is beyond.
	bitmap:         []byte,
	// The files copied in Explorer.
	files:          []string,
}

destroy_clipboard_image :: proc(image: Clipboard_Image, allocator := context.allocator) {
	delete(image.png, allocator)
	delete(image.bitmap_v5, allocator)
	delete(image.bitmap, allocator)
	for file in image.files {
		delete(file, allocator)
	}
	delete(image.files, allocator)
}
