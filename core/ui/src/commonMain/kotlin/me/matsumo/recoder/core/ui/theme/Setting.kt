package me.matsumo.recoder.core.ui.theme

import androidx.compose.runtime.staticCompositionLocalOf
import me.matsumo.recoder.core.model.AppConfig
import me.matsumo.recoder.core.model.AppSetting

val LocalAppSetting = staticCompositionLocalOf {
    AppSetting.DEFAULT
}

val LocalAppConfig = staticCompositionLocalOf<AppConfig> {
    error("No AppConfig provided")
}
