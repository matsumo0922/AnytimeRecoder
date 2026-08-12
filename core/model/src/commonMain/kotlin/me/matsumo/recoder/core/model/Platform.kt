package me.matsumo.recoder.core.model

expect val currentPlatform: Platform

enum class Platform {
    Android,
    IOS,
}
