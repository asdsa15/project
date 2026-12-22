allprojects {
    repositories {
        maven { url = uri("https://maven.aliyun.com/repository/google") }
        maven { url = uri("https://maven.aliyun.com/repository/public") }
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
    tasks.configureEach {
        if (name.contains("lintVital", ignoreCase = true)) {
            enabled = false
        }
    }
}

// maplibre_gl 0.28.1 在自身脚本中声明 Java 21 编译目标；项目默认工具链为 JDK 17。
// 该插件源码不使用 Java 21 专有语法：在插件工程求值完成后把 compileOptions 与
// JavaCompile 任务统一回落到 17，兼容现有 JDK 17 工具链（JDK 21 环境同样可编译）。
subprojects {
    if (name == "maplibre_gl") {
        afterEvaluate {
            try {
                val androidExt = extensions.findByName("android")
                val co = androidExt?.javaClass?.methods
                    ?.firstOrNull { it.name == "getCompileOptions" && it.parameterCount == 0 }
                    ?.invoke(androidExt)
                if (co != null) {
                    val methods = co.javaClass.methods
                    val setSrc = methods.firstOrNull { it.name == "setSourceCompatibility" && it.parameterCount == 1 }
                    val setTgt = methods.firstOrNull { it.name == "setTargetCompatibility" && it.parameterCount == 1 }
                    runCatching { setSrc?.invoke(co, JavaVersion.VERSION_17) }
                        .recoverCatching { setSrc?.invoke(co, "17") }
                    runCatching { setTgt?.invoke(co, JavaVersion.VERSION_17) }
                        .recoverCatching { setTgt?.invoke(co, "17") }
                }
            } catch (_: Throwable) {
            }
            tasks.withType<JavaCompile>().configureEach {
                sourceCompatibility = "17"
                targetCompatibility = "17"
            }
            tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinCompile>().configureEach {
                compilerOptions.jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
