package primitive

import me.matsumo.recoder.configureDetekt
import me.matsumo.recoder.library
import me.matsumo.recoder.libs
import me.matsumo.recoder.plugin
import org.gradle.api.Plugin
import org.gradle.api.Project
import org.gradle.kotlin.dsl.dependencies

class DetektPlugin : Plugin<Project> {
    override fun apply(target: Project) {
        with(target) {
            pluginManager.apply(libs.plugin("detekt").pluginId)

            configureDetekt()

            dependencies {
                "detektPlugins"(libs.library("detekt-formatting"))
                "detektPlugins"(libs.library("compose-rules-detekt"))
            }
        }
    }
}
