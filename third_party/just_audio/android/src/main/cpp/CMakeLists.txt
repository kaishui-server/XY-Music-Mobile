cmake_minimum_required(VERSION 3.22.1)
project(xy_anime_fx C)

add_library(xy_anime_fx SHARED
    anime_fx_jni.c
    ../../../../../../rust/src/player/animefx.c
)
target_compile_options(xy_anime_fx PRIVATE -fvisibility=hidden)
target_link_libraries(xy_anime_fx PRIVATE m)
