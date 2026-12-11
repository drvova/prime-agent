---
name: attach-image
description: Load an on-disk image (PNG, JPEG, GIF, WebP) or PDF pages into the model's context as a viewable attachment so the model can directly SEE it — for screenshots, diagrams, charts, photos, or scanned pages. Use this when you need to perceive an image's visual contents. Requires a vision-capable model.
---

# Attach Image

Load images from disk into the model's context, the same way a pasted image
is sent, so you can look at them.

## When to use this

- The user points at an image file and wants you to look at it.
- You need to read text, a chart, a diagram or a layout from an image.
- A screenshot needs visual interpretation.

## When not to

For programmatic work on an image (measuring, cropping, hashing, comparing
bytes) run a program on it with `bash` instead; the kernel has no image
library, and reading the bytes does not show the image:

```janet
(print ((bash "file diagram.png && sha256sum diagram.png") :stdout))
```

## Usage

```janet
(attach-image "diagram.png")
(attach-image ["a.png" "b.jpg"])
(attach-image "report.pdf" :pages [1 3])   # PDF pages 1 and 3
(attach-image "scan.pdf" :pages "2-4")      # a page range
```

It returns a line saying what was loaded. A PDF loads its first page by
default, or the pages `:pages` names (a number, a list, or a string such as
`"1,3,7-9"`; at most 10), rendered by poppler (`pdftoppm` and `pdfinfo` on
PATH). An image over 3.75 MB is refused; it is not scaled. Supported
formats: PNG, JPEG, GIF, WebP and PDF pages.

On a model that takes no images, spawn a child on one that does and ask it to
attach the file and describe it:
`(rlm-spawn "Attach diagram.png and describe it" :model "<vision model id>")`.
