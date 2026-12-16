package com.quickscreen.tv

import android.app.Application
import coil.ImageLoader
import coil.ImageLoaderFactory
import coil.decode.SvgDecoder

class QuickScreenApp : Application(), ImageLoaderFactory {
    override fun newImageLoader(): ImageLoader =
        ImageLoader.Builder(this)
            .addLastModifiedToFileCacheKey(true)
            .components {
                add(SvgDecoder.Factory())
            }
            .build()
}
