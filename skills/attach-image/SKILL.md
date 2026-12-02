---
name: attach-image
description: Load an on-disk image (PNG, JPEG, GIF, WebP) or PDF pages into the model's context as a viewable attachment so the model can directly SEE it — for screenshots, diagrams, charts, photos, or scanned pages. Use this when you need to perceive an image's visual contents. Requires a vision-capable model; errors clearly otherwise.
---

# Attach Image

Load on-disk images into the model's context as multimodal attachments. The
image is sent to the model the same way a pasted image is, so the model can
actually look at it.

## When to use this

- The user points at an image file and wants you to look at it.
- You need to read text, a chart, a diagram, or a layout from an image.
- A screenshot needs visual interpretation.

## When NOT to use this

For *programmatic* work on an image — measuring pixels, cropping, resizing,
computing a hash, comparing files byte-by-byte — run a tool on it with `bash`
instead (the kernel has no image library):

```scheme
(displayln (hash-ref (bash "file diagram.png && sha256sum diagram.png") 'output))
```

That path does not put the image in the model's context; it only lets you
compute over it. Use `attach-image` when you need to *see* the image.

## Usage

```scheme
(attach-image "diagram.png")
(attach-image "a.png" "b.jpg")
(attach-image "report.pdf" #:pages (list 1 3))   ; PDF pages 1 and 3
(attach-image "scan.pdf" #:pages "2-4")          ; a page range
```

It returns a line saying what was loaded. Large images are resized and
compressed before they are loaded into context. Animated images that need
compression are flattened to their first frame. Transparent images that need
compression are composited onto a neutral gray background. Extremely large
images are rejected by size and pixel count before full processing. The
original file is left untouched.

A PDF loads its pages rendered as images (charts, scans, layouts its text
does not show): the first page by default, or those `#:pages` names, at most
10 in a call. Each is named `report.pdf page N of M`. Rendering needs poppler
(`pdftoppm` and `pdfinfo`) on PATH; the error says how to install it.

To read one fact off an image without loading it into your context, ask a
vision model about it instead; the answer is the call's value:

```scheme
(attach-image "screenshot.png" #:ask "What does the error dialog say?")
(attach-image "screenshot.png" #:crop (list 0 0 800 200) #:ask "Which tab is selected?")
(attach-image "report.pdf" #:pages 3 #:ask "What is the Q3 total in the chart?")
```

It asks your own model when it takes images, else the `imageModel` setting's.
On a model that takes no images, a plain `(attach-image path)` returns the
`imageModel`'s description of the image as text, marked as a description.

Supported formats: PNG, JPEG, GIF, WebP, and PDF pages. It raises if a file is not a
supported image, or if no model that sees images is available (the current
model is not vision-capable and no `imageModel` is set); in that case spawn a
child on a model whose `(session-info "models")` row has `image_input` `#t`
and ask it to attach the file and describe it.
