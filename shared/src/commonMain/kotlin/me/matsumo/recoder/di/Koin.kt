package me.matsumo.recoder.di

import me.matsumo.recoder.core.billing.di.billingModule
import me.matsumo.recoder.core.common.di.commonModule
import me.matsumo.recoder.core.datasource.di.dataSourceModule
import me.matsumo.recoder.core.repository.di.repositoryModule
import me.matsumo.recoder.feature.billing.di.billingFeatureModule
import me.matsumo.recoder.feature.home.di.homeModule
import me.matsumo.recoder.feature.setting.di.settingModule
import org.koin.core.KoinApplication

fun KoinApplication.applyModules() {
    modules(appModule)

    modules(commonModule)
    modules(billingModule)
    modules(dataSourceModule)
    modules(repositoryModule)

    modules(homeModule)
    modules(settingModule)
    modules(billingFeatureModule)
}
