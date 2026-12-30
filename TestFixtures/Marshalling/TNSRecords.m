#import "TNSRecords.h"

#if __IPHONE_OS_VERSION_MAX_ALLOWED < 110000
typedef vector_float2 simd_float2;
typedef vector_float3 simd_float3;
typedef vector_float4 simd_float4;
#define simd_make_float2(a, b) \
    { a, b }
#define simd_make_float3(a, b, c) \
    { a, b, c }
#define simd_make_float4(a, b, c, d) \
    { a, b, c, d }
#endif

TNSVerySimpleStruct getSimpleStruct() {
    TNSVerySimpleStruct simpleStruct = { .x1 = 100, .y1 = { { .x2 = 10, .x3 = 20 }, { .x2 = 30, .x3 = 40 } } };

    return simpleStruct;
}

NestedSimpleStruct getNestedStruct() {
    NestedSimpleStruct simpleStruct = { .y1 = { .x2 = 12.34, .x3 = 3.675 }, .y2 = { .x2 = 31.34, .x3 = 67.675 } };
    return simpleStruct;
}

CGRect getRectStruct() {
    CGRect result = { .origin = { .x = 10, .y = 20 }, .size = { .width = 30, .height = 40 } };
    return result;
}

TNSComplexStruct getComplexStruct() {
    TNSComplexStruct result = { .x1 = 100, .y1 = { { .x2 = 10, .y2 = { .x3 = { 1, 2 } } }, { .x2 = 20, .y2 = { .x3 = { 3, 4 } } } }, .x4 = 123456 };

    return result;
}

TNSStructWithFloat2 getStructWithFloat2() {
    TNSStructWithFloat2 result = {
        .f = getFloat2(),
        .i = 5
    };

    return result;
}

TNSStructWith2Floats getStructWith2Floats() {
    TNSStructWith2Floats result = {
        .f1 = 1.2345,
        .f2 = 2.3456
    };

    return result;
}

TNSStructWith3Floats getStructWith3Floats() {
    TNSStructWith3Floats result = {
        .f1 = 1.2345,
        .f2 = 2.3456,
        .f3 = 3.4567
    };

    return result;
}

TNSStructWith4Floats getStructWith4Floats() {
    TNSStructWith4Floats result = {
        .f1 = 1.2345,
        .f2 = 2.3456,
        .f3 = 3.4567,
        .f4 = 4.5678
    };

    return result;
}

TNSStructWith2Doubles getStructWith2Doubles() {
    TNSStructWith2Doubles result = {
        .d1 = 1.2345,
        .d2 = 2.3456
    };

    return result;
}

TNSStructWith3Doubles getStructWith3Doubles() {
    TNSStructWith3Doubles result = {
        .d1 = 1.2345,
        .d2 = 2.3456,
        .d3 = 3.4567
    };

    return result;
}

TNSStructWith4Doubles getStructWith4Doubles() {
    TNSStructWith4Doubles result = {
        .d1 = 1.2345,
        .d2 = 2.3456,
        .d3 = 3.4567,
        .d4 = 4.5678
    };

    return result;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wconditional-uninitialized"

matrix_float2x2 getMatrixFloat2x2() {
    matrix_float2x2 result;
    float pi = 3.1415;
    for (int i = 0; i < 4; i++) {
        result.columns[i % 2][i / 2] = i * pi;
    }
    return result;
}

matrix_float2x3 getMatrixFloat2x3() {
    matrix_float2x3 result;
    float pi = 3.1415;
    for (int i = 0; i < 6; i++) {
        result.columns[i % 2][i / 2] = i * pi;
    }
    return result;
}

matrix_float2x4 getMatrixFloat2x4() {
    matrix_float2x4 result;
    float pi = 3.1415;
    for (int i = 0; i < 8; i++) {
        result.columns[i % 2][i / 2] = i * pi;
    }
    return result;
}

matrix_float3x2 getMatrixFloat3x2() {
    matrix_float3x2 result;
    float pi = 3.1415;
    for (int i = 0; i < 6; i++) {
        result.columns[i % 3][i / 3] = i * pi;
    }
    return result;
}

matrix_float3x3 getMatrixFloat3x3() {
    matrix_float3x3 result;
    float pi = 3.1415;
    for (int i = 0; i < 9; i++) {
        result.columns[i % 3][i / 3] = i * pi;
    }
    return result;
}

matrix_float3x4 getMatrixFloat3x4() {
    matrix_float3x4 result;
    float pi = 3.1415;
    for (int i = 0; i < 12; i++) {
        result.columns[i % 3][i / 3] = i * pi;
    }
    return result;
}

matrix_float4x2 getMatrixFloat4x2() {
    matrix_float4x2 result;
    float pi = 3.1415;
    for (int i = 0; i < 8; i++) {
        result.columns[i % 4][i / 4] = i * pi;
    }
    return result;
}

matrix_float4x3 getMatrixFloat4x3() {
    matrix_float4x3 result;
    float pi = 3.1415;
    for (int i = 0; i < 12; i++) {
        result.columns[i % 4][i / 4] = i * pi;
    }
    return result;
}

matrix_float4x4 getMatrixFloat4x4() {
    matrix_float4x4 result;
    float pi = 3.1415;
    for (int i = 0; i < 16; i++) {
        result.columns[i % 4][i / 4] = i * pi;
    }
    return result;
}

matrix_double2x2 getMatrixDouble2x2() {
    matrix_double2x2 result;
    double pi = 3.1415;
    for (int i = 0; i < 4; i++) {
        result.columns[i % 2][i / 2] = i * pi;
    }
    return result;
}

matrix_double2x3 getMatrixDouble2x3() {
    matrix_double2x3 result;
    double pi = 3.1415;
    for (int i = 0; i < 6; i++) {
        result.columns[i % 2][i / 2] = i * pi;
    }
    return result;
}

matrix_double2x4 getMatrixDouble2x4() {
    matrix_double2x4 result;
    double pi = 3.1415;
    for (int i = 0; i < 8; i++) {
        result.columns[i % 2][i / 2] = i * pi;
    }
    return result;
}

matrix_double3x2 getMatrixDouble3x2() {
    matrix_double3x2 result;
    double pi = 3.1415;
    for (int i = 0; i < 6; i++) {
        result.columns[i % 3][i / 3] = i * pi;
    }
    return result;
}

matrix_double3x3 getMatrixDouble3x3() {
    matrix_double3x3 result;
    double pi = 3.1415;
    for (int i = 0; i < 9; i++) {
        result.columns[i % 3][i / 3] = i * pi;
    }
    return result;
}

matrix_double3x4 getMatrixDouble3x4() {
    matrix_double3x4 result;
    double pi = 3.1415;
    for (int i = 0; i < 12; i++) {
        result.columns[i % 3][i / 3] = i * pi;
    }
    return result;
}

matrix_double4x2 getMatrixDouble4x2() {
    matrix_double4x2 result;
    double pi = 3.1415;
    for (int i = 0; i < 8; i++) {
        result.columns[i % 4][i / 4] = i * pi;
    }
    return result;
}

matrix_double4x3 getMatrixDouble4x3() {
    matrix_double4x3 result;
    double pi = 3.1415;
    for (int i = 0; i < 12; i++) {
        result.columns[i % 4][i / 4] = i * pi;
    }
    return result;
}

matrix_double4x4 getMatrixDouble4x4() {
    matrix_double4x4 result;
    double pi = 3.1415;
    for (int i = 0; i < 16; i++) {
        result.columns[i % 4][i / 4] = i * pi;
    }
    return result;
}

#pragma warning( pop )

matrix_float2x2 doubleMatrixFloat2x2(matrix_float2x2 m) {
    for (int i = 0; i < 4; i++) {
        m.columns[i % 2][i / 2] *= 2;
    }
    return m;
}

matrix_float2x3 doubleMatrixFloat2x3(matrix_float2x3 m) {
    for (int i = 0; i < 6; i++) {
        m.columns[i % 2][i / 2] *= 2;
    }
    return m;
}

matrix_float2x4 doubleMatrixFloat2x4(matrix_float2x4 m) {
    for (int i = 0; i < 8; i++) {
        m.columns[i % 2][i / 2] *= 2;
    }
    return m;
}

matrix_float3x2 doubleMatrixFloat3x2(matrix_float3x2 m) {
    for (int i = 0; i < 6; i++) {
        m.columns[i % 3][i / 3] *= 2;
    }
    return m;
}

matrix_float3x3 doubleMatrixFloat3x3(matrix_float3x3 m) {
    for (int i = 0; i < 9; i++) {
        m.columns[i % 3][i / 3] *= 2;
    }
    return m;
}

matrix_float3x4 doubleMatrixFloat3x4(matrix_float3x4 m) {
    for (int i = 0; i < 12; i++) {
        m.columns[i % 3][i / 3] *= 2;
    }
    return m;
}

matrix_float4x2 doubleMatrixFloat4x2(matrix_float4x2 m) {
    for (int i = 0; i < 8; i++) {
        m.columns[i % 4][i / 4] *= 2;
    }
    return m;
}

matrix_float4x3 doubleMatrixFloat4x3(matrix_float4x3 m) {
    for (int i = 0; i < 12; i++) {
        m.columns[i % 4][i / 4] *= 2;
    }
    return m;
}

matrix_float4x4 doubleMatrixFloat4x4(matrix_float4x4 m) {
    for (int i = 0; i < 16; i++) {
        m.columns[i % 4][i / 4] *= 2;
    }
    return m;
}

matrix_double2x2 doubleMatrixDouble2x2(matrix_double2x2 m) {
    for (int i = 0; i < 4; i++) {
        m.columns[i % 2][i / 2] *= 2;
    }
    return m;
}

matrix_double2x3 doubleMatrixDouble2x3(matrix_double2x3 m) {
    for (int i = 0; i < 6; i++) {
        m.columns[i % 2][i / 2] *= 2;
    }
    return m;
}

matrix_double2x4 doubleMatrixDouble2x4(matrix_double2x4 m) {
    for (int i = 0; i < 8; i++) {
        m.columns[i % 2][i / 2] *= 2;
    }
    return m;
}

matrix_double3x2 doubleMatrixDouble3x2(matrix_double3x2 m) {
    for (int i = 0; i < 6; i++) {
        m.columns[i % 3][i / 3] *= 2;
    }
    return m;
}

matrix_double3x3 doubleMatrixDouble3x3(matrix_double3x3 m) {
    for (int i = 0; i < 9; i++) {
        m.columns[i % 3][i / 3] *= 2;
    }
    return m;
}

matrix_double3x4 doubleMatrixDouble3x4(matrix_double3x4 m) {
    for (int i = 0; i < 12; i++) {
        m.columns[i % 3][i / 3] *= 2;
    }
    return m;
}

matrix_double4x2 doubleMatrixDouble4x2(matrix_double4x2 m) {
    for (int i = 0; i < 8; i++) {
        m.columns[i % 4][i / 4] *= 2;
    }
    return m;
}

matrix_double4x3 doubleMatrixDouble4x3(matrix_double4x3 m) {
    for (int i = 0; i < 12; i++) {
        m.columns[i % 4][i / 4] *= 2;
    }
    return m;
}

matrix_double4x4 doubleMatrixDouble4x4(matrix_double4x4 m) {
    for (int i = 0; i < 16; i++) {
        m.columns[i % 4][i / 4] *= 2;
    }
    return m;
}

simd_float2 getFloat2() {
    simd_float2 float2 = simd_make_float2(1.2345, 2.3456);
    return float2;
}

simd_float3 getFloat3() {
    simd_float3 float3 = simd_make_float3(1.2345, 2.3456, 3.4567);
    return float3;
}

simd_float4 getFloat4() {
    simd_float4 float4 = simd_make_float4(1.2345, 2.3456, 3.4567, 4.5678);
    return float4;
}

simd_double2 getDouble2() {
    simd_double2 d = simd_make_double2(1.2345, 2.3456);
    return d;
}

simd_double3 createDouble3() {
    simd_double3 d = simd_make_double3(1.2345, 2.3456, 3.4567);
    simd_double3 d2 = simd_make_double3(0, 0, 0);
    simd_double3 res = d + d2;
    return res;
}

simd_double3 getDouble3() {
    simd_double3 res = createDouble3();
    return res;
}

simd_double4 getDouble4() {
    simd_double4 d = simd_make_double4(1.2345, 2.3456, 3.4567, 4.5678);
    return d;
}

simd_double2 incrementDouble2(simd_double2 v) {
    simd_double2 result = v + simd_make_double2(1, 1);
    return result;
}

simd_double3 incrementDouble3(simd_double3 v) {
    simd_double3 result = v + simd_make_double3(1, 1, 1);
    return result;
}

simd_double4 incrementDouble4(simd_double4 v) {
    simd_double4 result = v + simd_make_double4(1, 1, 1, 1);
    return result;
}

simd_float2 incrementFloat2(simd_float2 v) {
    simd_float2 result = v + simd_make_float2(1, 1);
    return result;
}

simd_float3 incrementFloat3(simd_float3 v) {
    simd_float3 result = v + simd_make_float3(1, 1, 1);
    return result;
}

simd_float4 incrementFloat4(simd_float4 v) {
    simd_float4 result = v + simd_make_float4(1, 1, 1, 1);
    return result;
}

StructWithFloatAndDouble getStructWithFloatAndDouble() {
    StructWithFloatAndDouble str;
    str.fl = 3.14;
    str.dbl = 1.414;
    return str;
}

StructWithVectorAndDouble getStructWithVectorAndDouble() {
    StructWithVectorAndDouble str;
    str.fl = simd_make_float4(1.2345, 2.3456, 3.4567, 4.5678);
    str.dbl = 1.67;
    return str;
}

simd_float3 _SCNVector3ToFloat3(SCNVector3 v) {
    return SCNVector3ToFloat3(v);
}

simd_float4 _SCNVector4ToFloat4(SCNVector4 v) {
    return SCNVector4ToFloat4(v);
}

simd_float4x4 _SCNMatrix4ToMat4(SCNMatrix4 m) {
    return SCNMatrix4ToMat4(m);
}

SCNVector3 _SCNVector3FromFloat3(simd_float3 v) {
    return SCNVector3FromFloat3(v);
}

SCNVector4 _SCNVector4FromFloat4(simd_float4 v) {
    return SCNVector4FromFloat4(v);
}

SCNMatrix4 _SCNMatrix4FromMat4(simd_float4x4 m) {
    return SCNMatrix4FromMat4(m);
}

CGRect getStructFromCallback(CGRect (*f)()) {
    CGRect rect = f();
    return rect;
}

TNSPackedStruct getPackedStruct() { return (TNSPackedStruct){1, 2.5, 3, {4, 5}}; }

double sumPackedStruct(TNSPackedStruct value) {
  return value.a + value.b + value.c + value.inner.d + value.inner.e;
}

TNSStructWithPackedPart getStructWithPackedPart() {
  return (TNSStructWithPackedPart){1, {2, 300000}, 4};
}

int64_t sumStructWithPackedPart(TNSStructWithPackedPart value) {
  return (int64_t)value.a + value.part.b + value.part.c + value.d;
}

TNSBitfieldStruct getBitfieldStruct() {
  return (TNSBitfieldStruct){
      .a = 5, .b = -7, .c = true, .wide = 1ULL << 49 | 3, .tail = -2, .number = 1.5};
}

NSString* describeBitfieldStruct(TNSBitfieldStruct value) {
  return [NSString stringWithFormat:@"%u %d %d %llu %d %g", value.a, value.b, value.c,
                                    (unsigned long long)value.wide, value.tail, value.number];
}

TNSPaddedStruct getPaddedStruct(uint8_t padding) {
  TNSPaddedStruct result;
  memset(&result, padding, sizeof(result));
  result.a = 1.5;
  result.b = 2;
  return result;
}

double sumPaddedStructs(TNSPaddedStruct* values, int32_t count) {
  double result = 0;
  for (int32_t i = 0; i < count; i++) {
    result += values[i].a + values[i].b;
  }
  return result;
}

NSString* describeStructAroundStructs(TNSStructAroundStructs* value) {
  return [NSString stringWithFormat:@"%d %g %g %d %d %d %d %lld %d %d %d %d %d", value->a,
                                    value->b.d1, value->b.d2, value->c, value->d.x, value->d.y,
                                    value->e == NULL ? 0 : *value->e, value->h.f, value->h.g,
                                    value->i, value->j[0], value->j[1], value->k];
}

TNSStructWithFlexibleArray* getStructWithFlexibleArray() {
  static struct {
    int32_t count;
    int16_t items[3];
  } value = {3, {10, 20, 30}};
  return (TNSStructWithFlexibleArray*)&value;
}

TNSStructAroundVector getStructAroundVector() { return (TNSStructAroundVector){1, {2, 3, 4}, 5}; }

float sumStructAroundVector(TNSStructAroundVector value) {
  return value.a + value.b.x + value.b.y + value.b.z + value.c;
}
