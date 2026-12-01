#[compute]
#version 450
#extension GL_EXT_control_flow_attributes : enable
#define DEPTH_BUDGET 1
#define CORTAO_SAMPLE_COUNT 32
#define CORTAO_GLSL 1
#define CORTAO_PERSPECTIVE_PROJECTION 1
#define CORTAO_RAY_COUNT 32
#define CORTAO_OCCLUDER_LOOKUP_TABLE 1
#include "CORTAOBase.h"
#include "reference.inc"
#include "main.inc"
