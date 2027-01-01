// Fixture for the Wasm ABI v2 binary broadcast using real ReactPhysics3D.
#include <cstddef>
#include <cstdint>
#include <reactphysics3d/reactphysics3d.h>

namespace {
using namespace reactphysics3d;
alignas(8) char request[65536];
alignas(4) float position_buf[2];

struct DevolveStepHeader {
    uint32_t flags;
    uint32_t reserved;
    uint32_t out_ptr;
    uint32_t out_len;
    uint32_t records_ptr;
    uint32_t records_len;
    uint64_t targets_mask;
    uint64_t kick_mask;
    uint64_t wake_at_ms;
};

alignas(8) DevolveStepHeader header;

struct Simulation {
    PhysicsCommon physics;
    PhysicsWorld* world = physics.createPhysicsWorld();
    RigidBody* box = world->createRigidBody(
        Transform(Vector3(0, 3, 0), Quaternion::identity()));

    Simulation() {
        const auto identity = Transform::identity();
        auto* floor = world->createRigidBody(
            Transform(Vector3(0, -0.5f, 0), Quaternion::identity()));
        floor->setType(BodyType::STATIC);
        floor->addCollider(physics.createBoxShape(Vector3(20, 0.5f, 20)), identity);
        box->addCollider(physics.createBoxShape(Vector3(0.5f, 0.5f, 0.5f)), identity);
    }
};
} // namespace

extern "C" uint32_t alloc(uint32_t size) {
    return size < sizeof(request) ? uint32_t(reinterpret_cast<uintptr_t>(request)) : 0;
}

extern "C" uint32_t on_step(
    int32_t /*tick*/,
    int64_t /*now_ms*/,
    const uint8_t* events,
    uint32_t events_len
) {
    static Simulation simulation;
    uint32_t off = 0;
    while (off + 8 <= events_len) {
        const uint8_t tag = events[off];
        const uint16_t len = uint16_t(events[off + 2]) | (uint16_t(events[off + 3]) << 8);
        if (off + 8 + len > events_len) break;
        if (tag == 3) {
            // INPUT: apply impulse.
            simulation.box->setLinearVelocity(Vector3(2, 0, 0));
        }
        off += (8 + uint32_t(len) + 7) & ~7u;
    }
    simulation.world->update(0.05f);
    const auto position = simulation.box->getTransform().getPosition();
    position_buf[0] = position.x;
    position_buf[1] = position.y;
    header = {
        /*flags=*/0x01, // SEND
        /*reserved=*/0,
        /*out_ptr=*/uint32_t(reinterpret_cast<uintptr_t>(position_buf)),
        /*out_len=*/sizeof(position_buf),
        /*records_ptr=*/0,
        /*records_len=*/0,
        /*targets_mask=*/UINT64_MAX,
        /*kick_mask=*/0,
        /*wake_at_ms=*/0,
    };
    return uint32_t(reinterpret_cast<uintptr_t>(&header));
}

// Link with --wrap to give the standalone libc an empty environment and no
// file descriptors without granting the worker WASI imports.
extern "C" int __wrap___wasi_fd_close(int) { return 8; }
extern "C" int __wrap___wasi_environ_sizes_get(size_t* count, size_t* size) {
    *count = *size = 0;
    return 0;
}
extern "C" int __wrap___wasi_environ_get(char**, char*) { return 0; }
