package me.matsumo.recoder.core.repository.di

import me.matsumo.recoder.core.repository.AppSettingRepository
import me.matsumo.recoder.core.repository.BillingRepository
import org.koin.core.module.dsl.singleOf
import org.koin.dsl.module

val repositoryModule = module {
    singleOf(::AppSettingRepository)
    singleOf(::BillingRepository)
}
