local _ = require("gettext")
local localize = require("localize")

localize.setup()

return {
    fullname = _("256-level grayscale dither"),
    description = _([[Converts 256-level grayscale images to 16-level grayscale using dithering, optimizing e-ink display quality.]]),
}
