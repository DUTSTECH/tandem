package app.tandem.core

import java.text.Normalizer

object FileNames {
    /** Turns a name from the other device into one that is safe to create in a folder and honest to display. */
    fun clean(raw: String): String {
        val out = StringBuilder()
        Normalizer.normalize(raw, Normalizer.Form.NFC).codePoints().forEach { c ->
            val bad = when (Character.getType(c).toByte()) {
                Character.CONTROL, Character.FORMAT, Character.LINE_SEPARATOR, Character.PARAGRAPH_SEPARATOR,
                Character.SURROGATE, Character.PRIVATE_USE, Character.UNASSIGNED -> true
                else -> c < 128 && c.toChar() in "/\\:*?\"<>|"
            }
            if (bad) out.append('_') else out.appendCodePoint(c)
        }
        val name = out.toString().trim().trimStart('.').trim()
        if (name.isEmpty()) return "file"
        val dot = name.lastIndexOf('.')
        val ext = if (dot > 0 && name.length - dot - 1 in 1..20) name.substring(dot) else ""
        var stem = name.removeSuffix(ext)
        while (stem.toByteArray().size > 180) stem = stem.substring(0, stem.offsetByCodePoints(stem.length, -1))
        return stem + ext
    }
}
