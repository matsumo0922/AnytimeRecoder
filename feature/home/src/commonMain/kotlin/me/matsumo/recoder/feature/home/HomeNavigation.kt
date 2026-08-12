package me.matsumo.recoder.feature.home

import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.navigation3.runtime.EntryProviderScope
import androidx.navigation3.runtime.NavKey
import me.matsumo.recoder.core.ui.screen.Destination

fun EntryProviderScope<NavKey>.homeEntry() {
    entry<Destination.Home> {
        HomeScreen(
            modifier = Modifier.fillMaxSize(),
        )
    }
}
