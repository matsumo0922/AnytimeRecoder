package me.matsumo.recoder.di

import me.matsumo.recoder.MainViewModel
import org.koin.core.module.dsl.viewModelOf
import org.koin.dsl.module

/**
 * Android アプリケーション層の依存関係を提供する Koin モジュール。
 */
internal val androidAppModule = module {
    viewModelOf(::MainViewModel)
}
