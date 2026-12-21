package com.quickscreen.tv.ui

import com.quickscreen.tv.config.WallpaperItem
import java.io.File
import java.io.IOException
import java.io.InputStream

// Return a display-only playlist. Neither uploads nor backup archives own these assets.
internal fun standbySlides(layout: String, items: List<WallpaperItem>, photos: List<WallpaperItem>): List<WallpaperItem> {
    val uploaded = items.filterNot { it.file.startsWith("builtin://") }
    return if (layout == "immersive" && uploaded.isEmpty()) photos else uploaded
}

// Both the GL and Compose renderers read files. Materialize the packaged JPEGs once,
// outside the user gallery, with atomic renames so a partial copy is never displayed.
internal fun prepareStandbyPhotos(directory: File, open: (String) -> InputStream): List<WallpaperItem> =
    listOf("alpine", "coast", "dunes").mapNotNull { name ->
        val file = File(directory, "$name.jpg")
        try {
            if (!file.isFile || file.length() == 0L) {
                directory.mkdirs()
                val temp = File.createTempFile(name, ".tmp", directory)
                try {
                    open("wallpapers/${file.name}").use { source ->
                        temp.outputStream().use { source.copyTo(it) }
                    }
                    if (temp.length() == 0L || !temp.renameTo(file)) return@mapNotNull null
                } finally {
                    temp.delete()
                }
            }
            WallpaperItem(id = "stock-$name", file = file.name)
        } catch (_: IOException) {
            null
        }
    }
