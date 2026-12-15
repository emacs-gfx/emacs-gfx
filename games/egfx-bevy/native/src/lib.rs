//! `egfx-bevy-core`: Authentic Bevy 0.15 ECS (`World`, `Schedule`, `Component`,
//! `Resource`, `Query`) driving *Prism Orbit*, a zero-copy 3D arcade action
//! game and live Emacs ECS level editor mounted directly on Emacs's `egfx` GPU
//! surface via `egfx-wgpu-core`'s `Mesh3dRenderer`.

use bevy_ecs::prelude::*;
use egfx_wgpu_core::abi::*;
use egfx_wgpu_core::gpu::{create_surface_from_egfx, get_shared_gpu, select_present_mode, GpuShared};
use egfx_wgpu_core::mesh3d::{
    mat4_look_at, mat4_mul, mat4_perspective, mat4_trs, Mesh3dRenderer, MeshUniforms, MeshVertex,
};
use glam::{Mat3, Quat, Vec3};
use std::f32::consts::{FRAC_PI_2, PI, TAU};
use std::ffi::{c_char, c_int, c_void, CStr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

const EGFX_BEVY_NATIVE_VERSION: i32 = 2;

// Canonical USB HID Usage Page 0x07 scancodes (from `egfx_abi.h`).
const EGFX_KEY_A: u32 = 4;
const EGFX_KEY_D: u32 = 7;
const EGFX_KEY_P: u32 = 19;
const EGFX_KEY_R: u32 = 21;
const EGFX_KEY_S: u32 = 22;
const EGFX_KEY_W: u32 = 26;
const EGFX_KEY_SPACE: u32 = 44;
const EGFX_KEY_RIGHT: u32 = 79;
const EGFX_KEY_LEFT: u32 = 80;
const EGFX_KEY_DOWN: u32 = 81;
const EGFX_KEY_UP: u32 = 82;

// Canonical Gamepad buttons and axes (from `egfx_abi.h`).
const EGFX_GP_BTN_SOUTH: u32 = 0;
const EGFX_GP_BTN_WEST: u32 = 2;
const EGFX_GP_BTN_NORTH: u32 = 3;
const EGFX_GP_BTN_L1: u32 = 4;
const EGFX_GP_BTN_R1: u32 = 5;
const EGFX_GP_BTN_START: u32 = 9;
const EGFX_GP_BTN_R3: u32 = 11;
const EGFX_GP_BTN_DPAD_UP: u32 = 12;
const EGFX_GP_BTN_DPAD_DOWN: u32 = 13;
const EGFX_GP_BTN_DPAD_LEFT: u32 = 14;
const EGFX_GP_BTN_DPAD_RIGHT: u32 = 15;
const EGFX_GP_AXIS_LEFT_X: u32 = 0;
const EGFX_GP_AXIS_LEFT_Y: u32 = 1;
const EGFX_GP_AXIS_RIGHT_X: u32 = 2;
const EGFX_GP_AXIS_RIGHT_Y: u32 = 3;

// Arena & gameplay tuning constants (single source of truth).
const FLOOR_Y: f32 = 0.0;
const ARENA_HALF: f32 = 4.6;
const ARENA_PLAY_HALF: f32 = 4.15;
const PLAYER_HALF_Y: f32 = 0.36;
const PLAYER_SPAWN: Vec3 = Vec3::new(0.0, FLOOR_Y + PLAYER_HALF_Y, 3.2);
const PLAYER_ACCEL: f32 = 30.0;
const PLAYER_MAX_SPEED: f32 = 6.2;
const PLAYER_DRAG: f32 = 8.0;
const PLAYER_JUMP_VEL: f32 = 7.2;
const PLAYER_GRAVITY: f32 = 19.5;
const MAX_HEARTS: u32 = 3;
const CRYSTAL_COLLECT_XZ: f32 = 0.78;
const CRYSTAL_COLLECT_Y: f32 = 0.95;
const HAZARD_HIT_Y: f32 = 0.58;
const COMBO_WINDOW_SEC: f32 = 3.2;
const INVULN_HIT_SEC: f32 = 1.6;
const DEFAULT_CAM_YAW: f32 = 0.42;
const DEFAULT_CAM_PITCH: f32 = 0.42;
const DEFAULT_CAM_ZOOM: f32 = 1.0;

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
enum GameState {
    Playing,
    Paused,
    GameOver,
}

impl GameState {
    fn as_str(self) -> &'static str {
        match self {
            GameState::Playing => "playing",
            GameState::Paused => "paused",
            GameState::GameOver => "gameover",
        }
    }
}

#[derive(Component, Copy, Clone, Debug, PartialEq, Eq)]
enum EntityRole {
    Player,
    Crystal,
    Hazard,
    Cube,
    Platform,
    Particle,
}

impl EntityRole {
    fn as_str(self) -> &'static str {
        match self {
            EntityRole::Player => "Player",
            EntityRole::Crystal => "Crystal",
            EntityRole::Hazard => "Hazard",
            EntityRole::Cube => "Cube",
            EntityRole::Platform => "Platform",
            EntityRole::Particle => "Particle",
        }
    }

    fn sort_key(self) -> u8 {
        match self {
            EntityRole::Player => 0,
            EntityRole::Crystal => 1,
            EntityRole::Hazard => 2,
            EntityRole::Cube => 3,
            EntityRole::Platform => 4,
            EntityRole::Particle => 5,
        }
    }
}

#[derive(Copy, Clone, Debug, PartialEq, Eq)]
enum ShapeKind {
    Box,
    Octahedron,
    PlayerPrism,
    Sentinel,
    ArenaDeck,
}

#[derive(Component, Clone)]
struct NameTag(String);

#[derive(Component, Copy, Clone)]
struct Transform3d {
    pos: Vec3,
    rot: Quat,
    scale: Vec3,
}

#[derive(Component, Copy, Clone)]
struct MeshVisual {
    shape: ShapeKind,
    half: Vec3,
    color: [f32; 3],
    accent: [f32; 3],
}

#[derive(Component, Copy, Clone)]
struct Platform;

#[derive(Component, Copy, Clone)]
struct Player {
    vel: Vec3,
    grounded: bool,
    coyote: f32,
    jump_buf: f32,
    invuln: f32,
    facing_yaw: f32,
}

#[derive(Component, Copy, Clone)]
struct Crystal {
    base_y: f32,
    phase: f32,
    spin_speed: f32,
}

#[derive(Copy, Clone, Debug)]
enum PatrolKind {
    Linear {
        start: Vec3,
        end: Vec3,
        speed: f32,
        phase: f32,
    },
    Orbital {
        center: Vec3,
        radius: f32,
        speed: f32,
        phase: f32,
    },
}

#[derive(Component, Copy, Clone)]
struct Hazard {
    patrol: PatrolKind,
    radius: f32,
    spin: Vec3,
}

#[derive(Component, Copy, Clone)]
struct Particle3d {
    vel: Vec3,
    age: f32,
    lifetime: f32,
    spin: Vec3,
    base_scale: f32,
}

#[derive(Component, Copy, Clone)]
struct DynamicBody {
    vel: Vec3,
}

#[derive(Resource, Default)]
struct SimClock {
    dt: f32,
    elapsed: f32,
}

#[derive(Resource, Clone)]
struct InputState {
    up: bool,
    down: bool,
    left: bool,
    right: bool,
    dpad_up: bool,
    dpad_down: bool,
    dpad_left: bool,
    dpad_right: bool,
    stick_x: f32,
    stick_y: f32,
    cam_stick_x: f32,
    cam_stick_y: f32,
    zoom_in: bool,
    zoom_out: bool,
    jump_pressed: bool,
    cam_yaw: f32,
}

impl Default for InputState {
    fn default() -> Self {
        Self {
            up: false,
            down: false,
            left: false,
            right: false,
            dpad_up: false,
            dpad_down: false,
            dpad_left: false,
            dpad_right: false,
            stick_x: 0.0,
            stick_y: 0.0,
            cam_stick_x: 0.0,
            cam_stick_y: 0.0,
            zoom_in: false,
            zoom_out: false,
            jump_pressed: false,
            cam_yaw: DEFAULT_CAM_YAW,
        }
    }
}

#[derive(Resource)]
struct GameSession {
    stage: u32,
    score: i64,
    hearts: u32,
    combo: u32,
    combo_timer: f32,
    crystals_left: u32,
    state: GameState,
    stage_clear_pending: bool,
    stats_dirty: bool,
}

impl Default for GameSession {
    fn default() -> Self {
        Self {
            stage: 1,
            score: 0,
            hearts: MAX_HEARTS,
            combo: 0,
            combo_timer: 0.0,
            crystals_left: 0,
            state: GameState::Playing,
            stage_clear_pending: false,
            stats_dirty: true,
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
enum GameEvent {
    CrystalCollected {
        score: i64,
        combo: u32,
        crystals: u32,
        stage: u32,
    },
    StageClear {
        stage: u32,
        score: i64,
        hearts: u32,
        crystals: u32,
    },
    PlayerHurt {
        hearts: u32,
        score: i64,
        gameover: bool,
    },
}

#[derive(Resource, Default)]
struct EventOutbox {
    events: Vec<GameEvent>,
}

// ---------------------------------------------------------------------------
// Bevy 0.15 ECS Gameplay Systems
// ---------------------------------------------------------------------------

fn player_control_system(
    clock: Res<SimClock>,
    mut input: ResMut<InputState>,
    mut session: ResMut<GameSession>,
    mut q: Query<(&mut Transform3d, &mut Player, &mut MeshVisual)>,
) {
    let dt = clock.dt;
    let Ok((mut tr, mut player, mut vis)) = q.get_single_mut() else {
        input.jump_pressed = false;
        return;
    };

    if session.state != GameState::Playing {
        input.jump_pressed = false;
        if session.state == GameState::GameOver {
            vis.color = [0.58, 0.20, 0.30];
            vis.accent = [0.35, 0.15, 0.22];
        }
        return;
    }

    if session.combo_timer > 0.0 {
        session.combo_timer = (session.combo_timer - dt).max(0.0);
        if session.combo_timer <= 0.0 && session.combo > 0 {
            session.combo = 0;
        }
    }

    player.invuln = (player.invuln - dt).max(0.0);
    player.coyote = (player.coyote - dt).max(0.0);
    player.jump_buf = (player.jump_buf - dt).max(0.0);
    if input.jump_pressed {
        player.jump_buf = 0.12;
        input.jump_pressed = false;
    }

    // Screen-relative horizontal ground axes derived from current orbit camera yaw.
    let (sy, cy) = input.cam_yaw.sin_cos();
    let cam_forward = Vec3::new(-sy, 0.0, -cy);
    let cam_right = Vec3::new(cy, 0.0, -sy);

    let mut ix = 0.0f32;
    let mut iz = 0.0f32;
    if input.right || input.dpad_right {
        ix += 1.0;
    }
    if input.left || input.dpad_left {
        ix -= 1.0;
    }
    if input.up || input.dpad_up {
        iz += 1.0;
    }
    if input.down || input.dpad_down {
        iz -= 1.0;
    }
    if input.stick_x.abs() > 0.18 {
        ix += input.stick_x;
    }
    if input.stick_y.abs() > 0.18 {
        // Gamepad stick_y is -1.0 up .. +1.0 down.
        iz -= input.stick_y;
    }

    let mut wish = cam_right * ix + cam_forward * iz;
    let wish_len = wish.length();
    if wish_len > 1.0 {
        wish /= wish_len;
    }

    let horiz = Vec3::new(player.vel.x, 0.0, player.vel.z);
    let next_horiz = if wish_len > 0.01 {
        let accel = if player.grounded {
            PLAYER_ACCEL
        } else {
            PLAYER_ACCEL * 0.72
        };
        let target = wish * PLAYER_MAX_SPEED;
        let diff = target - horiz;
        let max_step = accel * dt;
        if diff.length() <= max_step {
            target
        } else {
            horiz + diff.normalize() * max_step
        }
    } else {
        let drag = if player.grounded {
            PLAYER_DRAG
        } else {
            PLAYER_DRAG * 0.25
        };
        let factor = (-drag * dt).exp();
        let damped = horiz * factor;
        if damped.length_squared() < 1e-4 {
            Vec3::ZERO
        } else {
            damped
        }
    };

    player.vel.x = next_horiz.x;
    player.vel.z = next_horiz.z;

    if player.jump_buf > 0.0 && (player.grounded || player.coyote > 0.0) {
        player.vel.y = PLAYER_JUMP_VEL;
        player.grounded = false;
        player.coyote = 0.0;
        player.jump_buf = 0.0;
    }

    player.vel.y -= PLAYER_GRAVITY * dt;
    tr.pos += player.vel * dt;

    let min_y = FLOOR_Y + PLAYER_HALF_Y;
    if tr.pos.y <= min_y {
        tr.pos.y = min_y;
        player.vel.y = 0.0;
        player.grounded = true;
        player.coyote = 0.09;
    } else {
        player.grounded = false;
    }

    if tr.pos.x < -ARENA_PLAY_HALF {
        tr.pos.x = -ARENA_PLAY_HALF;
        if player.vel.x < 0.0 {
            player.vel.x = 0.0;
        }
    } else if tr.pos.x > ARENA_PLAY_HALF {
        tr.pos.x = ARENA_PLAY_HALF;
        if player.vel.x > 0.0 {
            player.vel.x = 0.0;
        }
    }
    if tr.pos.z < -ARENA_PLAY_HALF {
        tr.pos.z = -ARENA_PLAY_HALF;
        if player.vel.z < 0.0 {
            player.vel.z = 0.0;
        }
    } else if tr.pos.z > ARENA_PLAY_HALF {
        tr.pos.z = ARENA_PLAY_HALF;
        if player.vel.z > 0.0 {
            player.vel.z = 0.0;
        }
    }

    // Smooth yaw orientation + dynamic banking tilt into horizontal velocity.
    let speed = next_horiz.length();
    if speed > 0.25 {
        let target_yaw = next_horiz.x.atan2(next_horiz.z);
        let mut delta = (target_yaw - player.facing_yaw + PI).rem_euclid(TAU) - PI;
        let max_turn = 10.0 * dt;
        delta = delta.clamp(-max_turn, max_turn);
        player.facing_yaw += delta;
    } else {
        player.facing_yaw += 0.65 * dt;
    }

    let yaw_q = Quat::from_rotation_y(player.facing_yaw);
    let bank_q = if speed > 0.05 {
        let tilt_axis = Vec3::Y.cross(next_horiz).normalize_or_zero();
        let angle = (speed / PLAYER_MAX_SPEED).min(1.0) * 0.26;
        if tilt_axis.length_squared() > 0.5 {
            Quat::from_axis_angle(tilt_axis, angle)
        } else {
            Quat::IDENTITY
        }
    } else {
        Quat::IDENTITY
    };
    tr.rot = (bank_q * yaw_q).normalize();

    // Subtle airborne stretch.
    let stretch = if !player.grounded {
        1.0 + (player.vel.y.abs() / PLAYER_JUMP_VEL).min(1.0) * 0.14
    } else {
        1.0
    };
    let inv_xz = 1.0 / stretch.sqrt();
    tr.scale = Vec3::new(inv_xz, stretch, inv_xz);

    // Invulnerability blink feedback.
    if player.invuln > 0.0 {
        let flash = ((clock.elapsed * 16.0).sin()) > 0.0;
        if flash {
            vis.color = [1.0, 0.96, 0.80];
            vis.accent = [1.0, 0.65, 0.22];
        } else {
            vis.color = [0.16, 0.90, 1.0];
            vis.accent = [1.0, 0.84, 0.24];
        }
    } else {
        vis.color = [0.16, 0.90, 1.0];
        vis.accent = [1.0, 0.84, 0.24];
    }
}

fn crystal_anim_system(clock: Res<SimClock>, mut q: Query<(&mut Transform3d, &Crystal)>) {
    let t = clock.elapsed;
    let dt = clock.dt;
    for (mut tr, cry) in &mut q {
        tr.pos.y = cry.base_y + (t * 2.8 + cry.phase).sin() * 0.14;
        let dq = Quat::from_euler(
            glam::EulerRot::YXZ,
            cry.spin_speed * dt,
            0.35 * (t * 1.7 + cry.phase).cos() * dt,
            0.0,
        );
        tr.rot = (dq * tr.rot).normalize();
    }
}

fn eval_patrol_pos(patrol: &PatrolKind, t: f32) -> Vec3 {
    match *patrol {
        PatrolKind::Linear {
            start,
            end,
            speed,
            phase,
        } => {
            let alpha = 0.5 + 0.5 * (t * speed + phase).sin();
            start.lerp(end, alpha)
        }
        PatrolKind::Orbital {
            center,
            radius,
            speed,
            phase,
        } => {
            let a = phase + t * speed;
            Vec3::new(center.x + a.cos() * radius, center.y, center.z + a.sin() * radius)
        }
    }
}

fn hazard_patrol_system(
    clock: Res<SimClock>,
    session: Res<GameSession>,
    mut q: Query<(&mut Transform3d, &Hazard)>,
) {
    let t = clock.elapsed;
    let spin_scale = if session.state == GameState::GameOver {
        0.3
    } else {
        1.0
    };
    let dt = clock.dt * spin_scale;
    for (mut tr, haz) in &mut q {
        if session.state != GameState::GameOver {
            tr.pos = eval_patrol_pos(&haz.patrol, t);
        }
        let dq = Quat::from_euler(
            glam::EulerRot::YXZ,
            haz.spin.y * dt,
            haz.spin.x * dt,
            haz.spin.z * dt,
        );
        tr.rot = (dq * tr.rot).normalize();
    }
}

fn spawn_particle_burst(commands: &mut Commands, origin: Vec3, primary: [f32; 3], accent: [f32; 3], count: usize) {
    for i in 0..count {
        let angle = (i as f32) * (TAU / (count as f32));
        let radial = 2.6 + ((i % 3) as f32) * 0.95;
        let up = 3.2 + ((i % 4) as f32) * 0.7;
        let col = if i % 2 == 0 { primary } else { accent };
        commands.spawn((
            NameTag(format!("spark_{i}")),
            EntityRole::Particle,
            Transform3d {
                pos: origin,
                rot: Quat::IDENTITY,
                scale: Vec3::ONE,
            },
            MeshVisual {
                shape: ShapeKind::Box,
                half: Vec3::splat(0.11),
                color: col,
                accent: col,
            },
            Particle3d {
                vel: Vec3::new(angle.cos() * radial, up, angle.sin() * radial),
                age: 0.0,
                lifetime: 0.48 + ((i % 3) as f32) * 0.08,
                spin: Vec3::new(4.2, 6.0, 3.5),
                base_scale: 1.0,
            },
        ));
    }
}

fn collision_system(
    mut commands: Commands,
    mut session: ResMut<GameSession>,
    mut outbox: ResMut<EventOutbox>,
    mut player_q: Query<(&Transform3d, &mut Player)>,
    crystal_q: Query<(Entity, &Transform3d, &MeshVisual), With<Crystal>>,
    hazard_q: Query<(&Transform3d, &Hazard)>,
) {
    if session.state != GameState::Playing {
        return;
    }
    let Ok((p_tr, mut player)) = player_q.get_single_mut() else {
        return;
    };

    // 1. Collectible Prism Crystal pickups.
    let total_crystals = crystal_q.iter().count() as u32;
    let mut collected_now = 0u32;
    for (ent, c_tr, c_vis) in &crystal_q {
        let dx = p_tr.pos.x - c_tr.pos.x;
        let dz = p_tr.pos.z - c_tr.pos.z;
        let dy = (p_tr.pos.y - c_tr.pos.y).abs();
        if dx * dx + dz * dz <= CRYSTAL_COLLECT_XZ * CRYSTAL_COLLECT_XZ && dy <= CRYSTAL_COLLECT_Y {
            commands.entity(ent).despawn();
            collected_now += 1;
            if session.combo_timer > 0.0 {
                session.combo = (session.combo + 1).min(8);
            } else {
                session.combo = 1;
            }
            session.combo_timer = COMBO_WINDOW_SEC;
            session.score += 100 * (session.combo as i64);
            let remaining = total_crystals.saturating_sub(collected_now);
            session.crystals_left = remaining;
            session.stats_dirty = true;
            spawn_particle_burst(&mut commands, c_tr.pos, c_vis.color, [1.0, 0.96, 0.72], 10);
            outbox.events.push(GameEvent::CrystalCollected {
                score: session.score,
                combo: session.combo,
                crystals: remaining,
                stage: session.stage,
            });
            if remaining == 0 {
                session.stage_clear_pending = true;
            }
        }
    }
    if collected_now == 0 {
        session.crystals_left = total_crystals;
    }

    // 2. Patrolling Sentinel Hazard damage (skip if invulnerable or stage just cleared).
    if player.invuln > 0.0 || session.stage_clear_pending {
        return;
    }
    for (h_tr, haz) in &hazard_q {
        let dx = p_tr.pos.x - h_tr.pos.x;
        let dz = p_tr.pos.z - h_tr.pos.z;
        let dy = (p_tr.pos.y - h_tr.pos.y).abs();
        let hit_r = 0.36 + haz.radius;
        if dx * dx + dz * dz <= hit_r * hit_r && dy <= HAZARD_HIT_Y {
            session.hearts = session.hearts.saturating_sub(1);
            session.combo = 0;
            session.combo_timer = 0.0;
            session.stats_dirty = true;
            player.invuln = INVULN_HIT_SEC;
            let away = Vec3::new(dx, 0.0, dz)
                .try_normalize()
                .unwrap_or(Vec3::new(0.0, 0.0, 1.0));
            player.vel = away * 7.2 + Vec3::new(0.0, 3.4, 0.0);
            player.grounded = false;
            spawn_particle_burst(&mut commands, p_tr.pos, [1.0, 0.22, 0.32], [1.0, 0.78, 0.25], 12);
            let gameover = session.hearts == 0;
            if gameover {
                session.state = GameState::GameOver;
            }
            outbox.events.push(GameEvent::PlayerHurt {
                hearts: session.hearts,
                score: session.score,
                gameover,
            });
            break;
        }
    }
}

fn particle_system(
    mut commands: Commands,
    clock: Res<SimClock>,
    mut q: Query<(Entity, &mut Transform3d, &mut Particle3d)>,
) {
    let dt = clock.dt;
    for (ent, mut tr, mut pt) in &mut q {
        pt.age += dt;
        if pt.age >= pt.lifetime {
            commands.entity(ent).despawn();
            continue;
        }
        pt.vel.y -= 14.0 * dt;
        tr.pos += pt.vel * dt;
        if tr.pos.y < FLOOR_Y + 0.08 {
            tr.pos.y = FLOOR_Y + 0.08;
            pt.vel.y = pt.vel.y.abs() * 0.45;
            pt.vel.x *= 0.85;
            pt.vel.z *= 0.85;
        }
        let remain = (1.0 - pt.age / pt.lifetime).max(0.02);
        tr.scale = Vec3::splat(pt.base_scale * remain);
        let dq = Quat::from_euler(
            glam::EulerRot::YXZ,
            pt.spin.y * dt,
            pt.spin.x * dt,
            pt.spin.z * dt,
        );
        tr.rot = (dq * tr.rot).normalize();
    }
}

fn bounce_physics_system(
    clock: Res<SimClock>,
    mut q: Query<(&mut Transform3d, &mut DynamicBody, &MeshVisual)>,
) {
    let dt = clock.dt;
    for (mut tr, mut body, vis) in &mut q {
        body.vel.y -= 9.8 * dt;
        tr.pos += body.vel * dt;
        let floor_y = FLOOR_Y + vis.half.y * tr.scale.y;
        if tr.pos.y < floor_y {
            tr.pos.y = floor_y;
            body.vel.y = body.vel.y.abs() * 0.68;
            if body.vel.y < 0.25 {
                body.vel.y = 0.0;
            }
            body.vel.x *= 0.94;
            body.vel.z *= 0.94;
        }
        if tr.pos.x.abs() > ARENA_PLAY_HALF {
            tr.pos.x = tr.pos.x.clamp(-ARENA_PLAY_HALF, ARENA_PLAY_HALF);
            body.vel.x = -body.vel.x * 0.6;
        }
        if tr.pos.z.abs() > ARENA_PLAY_HALF {
            tr.pos.z = tr.pos.z.clamp(-ARENA_PLAY_HALF, ARENA_PLAY_HALF);
            body.vel.z = -body.vel.z * 0.6;
        }
        let dq = Quat::from_rotation_y(0.9 * dt);
        tr.rot = (dq * tr.rot).normalize();
    }
}

// ---------------------------------------------------------------------------
// Procedural 3D Geometry Builders (CCW outward winding for Mesh3dRenderer)
// ---------------------------------------------------------------------------

fn push_box_with_rot(
    verts: &mut Vec<MeshVertex>,
    indices: &mut Vec<u32>,
    pos: Vec3,
    rot_m: Mat3,
    half: Vec3,
    color: [f32; 3],
) {
    let faces: [([f32; 3], [[f32; 3]; 4]); 6] = [
        ([0.0, 0.0, 1.0], [[-1.0, -1.0, 1.0], [1.0, -1.0, 1.0], [1.0, 1.0, 1.0], [-1.0, 1.0, 1.0]]),
        ([0.0, 0.0, -1.0], [[1.0, -1.0, -1.0], [-1.0, -1.0, -1.0], [-1.0, 1.0, -1.0], [1.0, 1.0, -1.0]]),
        ([1.0, 0.0, 0.0], [[1.0, -1.0, 1.0], [1.0, -1.0, -1.0], [1.0, 1.0, -1.0], [1.0, 1.0, 1.0]]),
        ([-1.0, 0.0, 0.0], [[-1.0, -1.0, -1.0], [-1.0, -1.0, 1.0], [-1.0, 1.0, 1.0], [-1.0, 1.0, -1.0]]),
        ([0.0, 1.0, 0.0], [[-1.0, 1.0, 1.0], [1.0, 1.0, 1.0], [1.0, 1.0, -1.0], [-1.0, 1.0, -1.0]]),
        ([0.0, -1.0, 0.0], [[-1.0, -1.0, -1.0], [1.0, -1.0, -1.0], [1.0, -1.0, 1.0], [-1.0, -1.0, 1.0]]),
    ];
    for (n, corners) in faces {
        let base = verts.len() as u32;
        let wn = (rot_m * Vec3::from_array(n)).normalize_or_zero();
        for c in corners {
            let local = Vec3::new(c[0] * half.x, c[1] * half.y, c[2] * half.z);
            let wp = pos + rot_m * local;
            verts.push(MeshVertex {
                pos: wp.to_array(),
                normal: wn.to_array(),
                color,
            });
        }
        indices.extend_from_slice(&[base, base + 1, base + 2, base, base + 2, base + 3]);
    }
}

fn push_octahedron_with_rot(
    verts: &mut Vec<MeshVertex>,
    indices: &mut Vec<u32>,
    pos: Vec3,
    rot_m: Mat3,
    half: Vec3,
    color: [f32; 3],
) {
    let px = Vec3::new(half.x, 0.0, 0.0);
    let nx = Vec3::new(-half.x, 0.0, 0.0);
    let py = Vec3::new(0.0, half.y, 0.0);
    let ny = Vec3::new(0.0, -half.y, 0.0);
    let pz = Vec3::new(0.0, 0.0, half.z);
    let nz = Vec3::new(0.0, 0.0, -half.z);

    let raw_tris = [
        (py, pz, px),
        (py, px, nz),
        (py, nz, nx),
        (py, nx, pz),
        (ny, px, pz),
        (ny, nz, px),
        (ny, nx, nz),
        (ny, pz, nx),
    ];

    for (a, b, c) in raw_tris {
        let v0 = a;
        let mut v1 = b;
        let mut v2 = c;
        let mut n = (v1 - v0).cross(v2 - v0);
        if n.dot(v0 + v1 + v2) < 0.0 {
            std::mem::swap(&mut v1, &mut v2);
            n = -n;
        }
        let wn = (rot_m * n).normalize_or_zero().to_array();
        let base = verts.len() as u32;
        for local in [v0, v1, v2] {
            let wp = pos + rot_m * local;
            verts.push(MeshVertex {
                pos: wp.to_array(),
                normal: wn,
                color,
            });
        }
        indices.extend_from_slice(&[base, base + 1, base + 2]);
    }
}

fn push_visual(
    verts: &mut Vec<MeshVertex>,
    indices: &mut Vec<u32>,
    tr: &Transform3d,
    vis: &MeshVisual,
) {
    let rot_m = Mat3::from_quat(tr.rot);
    let scaled_half = vis.half * tr.scale;
    match vis.shape {
        ShapeKind::Box => {
            push_box_with_rot(verts, indices, tr.pos, rot_m, scaled_half, vis.color);
        }
        ShapeKind::Octahedron => {
            push_octahedron_with_rot(verts, indices, tr.pos, rot_m, scaled_half, vis.color);
            // Bright inner equatorial ring gleam for extra crystal readability.
            push_box_with_rot(
                verts,
                indices,
                tr.pos,
                rot_m * Mat3::from_rotation_y(FRAC_PI_2 * 0.5),
                Vec3::new(scaled_half.x * 0.62, scaled_half.y * 0.14, scaled_half.z * 0.62),
                vis.accent,
            );
        }
        ShapeKind::PlayerPrism => {
            // Core glowing cyan octahedron + golden crown ring + subtle ground contact shadow.
            push_octahedron_with_rot(
                verts,
                indices,
                tr.pos,
                rot_m,
                Vec3::new(scaled_half.x * 1.05, scaled_half.y * 1.15, scaled_half.z * 1.05),
                vis.color,
            );
            push_box_with_rot(
                verts,
                indices,
                tr.pos,
                rot_m * Mat3::from_rotation_y(FRAC_PI_2 * 0.5),
                Vec3::new(scaled_half.x * 0.92, scaled_half.y * 0.24, scaled_half.z * 0.92),
                vis.accent,
            );
            // Ground projection marker directly beneath player so 3D jump height reads immediately.
            let height_above = (tr.pos.y - (FLOOR_Y + PLAYER_HALF_Y)).max(0.0);
            let marker_scale = (1.0 - height_above * 0.16).clamp(0.45, 1.0);
            push_box_with_rot(
                verts,
                indices,
                Vec3::new(tr.pos.x, FLOOR_Y + 0.015, tr.pos.z),
                Mat3::IDENTITY,
                Vec3::new(0.28 * marker_scale, 0.012, 0.28 * marker_scale),
                [0.10, 0.52, 0.72],
            );
        }
        ShapeKind::Sentinel => {
            // Crimson sharp core + crossed rotating blades for unmistakable hazard silhouette.
            push_octahedron_with_rot(
                verts,
                indices,
                tr.pos,
                rot_m,
                Vec3::new(scaled_half.x * 0.92, scaled_half.y * 1.10, scaled_half.z * 0.92),
                vis.color,
            );
            push_box_with_rot(
                verts,
                indices,
                tr.pos,
                rot_m,
                Vec3::new(scaled_half.x * 1.25, scaled_half.y * 0.20, scaled_half.z * 0.22),
                vis.accent,
            );
            push_box_with_rot(
                verts,
                indices,
                tr.pos,
                rot_m,
                Vec3::new(scaled_half.x * 0.22, scaled_half.y * 0.20, scaled_half.z * 1.25),
                vis.accent,
            );
        }
        ShapeKind::ArenaDeck => {
            // Deep indigo-navy floating platform base hull.
            push_box_with_rot(
                verts,
                indices,
                tr.pos + Vec3::new(0.0, -0.34, 0.0),
                Mat3::IDENTITY,
                Vec3::new(ARENA_HALF + 0.18, 0.20, ARENA_HALF + 0.18),
                [0.055, 0.08, 0.155],
            );
            // Luminous cyan recessed grid bed shining through tile seams.
            push_box_with_rot(
                verts,
                indices,
                tr.pos + Vec3::new(0.0, -0.10, 0.0),
                Mat3::IDENTITY,
                Vec3::new(ARENA_HALF, 0.06, ARENA_HALF),
                [0.09, 0.34, 0.48],
            );
            // 5x5 dark-indigo checkerboard floor tiles with crisp recessed seams.
            let grid_n: i32 = 5;
            let span = (ARENA_HALF * 2.0) / (grid_n as f32);
            let tile_half = span * 0.5 - 0.06;
            for gx in 0..grid_n {
                for gz in 0..grid_n {
                    let cx = -ARENA_HALF + (gx as f32 + 0.5) * span;
                    let cz = -ARENA_HALF + (gz as f32 + 0.5) * span;
                    let even = (gx + gz) % 2 == 0;
                    let tile_col = if even { vis.color } else { vis.accent };
                    push_box_with_rot(
                        verts,
                        indices,
                        tr.pos + Vec3::new(cx, -0.045, cz),
                        Mat3::IDENTITY,
                        Vec3::new(tile_half, 0.045, tile_half),
                        tile_col,
                    );
                }
            }
            // Four luminous cyan corner pylons framing the floating platform.
            let corner = ARENA_HALF + 0.14;
            for (sx, sz) in [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)] {
                push_box_with_rot(
                    verts,
                    indices,
                    tr.pos + Vec3::new(sx * corner, 0.14, sz * corner),
                    Mat3::IDENTITY,
                    Vec3::new(0.18, 0.22, 0.18),
                    [0.24, 0.90, 1.0],
                );
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Stage Layouts & Entity Spawners
// ---------------------------------------------------------------------------

fn spawn_platform_entities(world: &mut World) {
    world.spawn((
        NameTag("arena_floor".to_string()),
        EntityRole::Platform,
        Platform,
        Transform3d {
            pos: Vec3::new(0.0, FLOOR_Y, 0.0),
            rot: Quat::IDENTITY,
            scale: Vec3::ONE,
        },
        MeshVisual {
            shape: ShapeKind::ArenaDeck,
            half: Vec3::new(ARENA_HALF, 0.20, ARENA_HALF),
            color: [0.10, 0.14, 0.26],
            accent: [0.13, 0.19, 0.33],
        },
    ));

    let rail_col = [0.14, 0.84, 0.98];
    let rail_off = ARENA_HALF + 0.08;
    let rails: [(&str, Vec3, Vec3); 4] = [
        ("rail_north", Vec3::new(0.0, 0.06, -rail_off), Vec3::new(ARENA_HALF, 0.07, 0.08)),
        ("rail_south", Vec3::new(0.0, 0.06, rail_off), Vec3::new(ARENA_HALF, 0.07, 0.08)),
        ("rail_east", Vec3::new(rail_off, 0.06, 0.0), Vec3::new(0.08, 0.07, ARENA_HALF)),
        ("rail_west", Vec3::new(-rail_off, 0.06, 0.0), Vec3::new(0.08, 0.07, ARENA_HALF)),
    ];
    for (name, pos, half) in rails {
        world.spawn((
            NameTag(name.to_string()),
            EntityRole::Platform,
            Platform,
            Transform3d {
                pos,
                rot: Quat::IDENTITY,
                scale: Vec3::ONE,
            },
            MeshVisual {
                shape: ShapeKind::Box,
                half,
                color: rail_col,
                accent: rail_col,
            },
        ));
    }
}

fn spawn_player_entity(world: &mut World, invuln: f32) {
    world.spawn((
        NameTag("prism_pilot".to_string()),
        EntityRole::Player,
        Transform3d {
            pos: PLAYER_SPAWN,
            rot: Quat::IDENTITY,
            scale: Vec3::ONE,
        },
        MeshVisual {
            shape: ShapeKind::PlayerPrism,
            half: Vec3::new(0.34, PLAYER_HALF_Y, 0.34),
            color: [0.16, 0.90, 1.0],
            accent: [1.0, 0.84, 0.24],
        },
        Player {
            vel: Vec3::ZERO,
            grounded: true,
            coyote: 0.0,
            jump_buf: 0.0,
            invuln,
            facing_yaw: PI,
        },
    ));
}

fn spawn_crystal_entity(world: &mut World, label: String, pos: Vec3, emerald: bool, phase: f32) -> Entity {
    let clamped = Vec3::new(
        pos.x.clamp(-ARENA_PLAY_HALF, ARENA_PLAY_HALF),
        pos.y.clamp(0.45, 3.5),
        pos.z.clamp(-ARENA_PLAY_HALF, ARENA_PLAY_HALF),
    );
    let (color, accent) = if emerald {
        ([0.16, 0.94, 0.62], [0.78, 1.0, 0.88])
    } else {
        ([1.0, 0.82, 0.18], [1.0, 0.96, 0.68])
    };
    world
        .spawn((
            NameTag(label),
            EntityRole::Crystal,
            Transform3d {
                pos: clamped,
                rot: Quat::IDENTITY,
                scale: Vec3::ONE,
            },
            MeshVisual {
                shape: ShapeKind::Octahedron,
                half: Vec3::new(0.28, 0.44, 0.28),
                color,
                accent,
            },
            Crystal {
                base_y: clamped.y,
                phase,
                spin_speed: 2.2,
            },
        ))
        .id()
}

fn spawn_hazard_entity(world: &mut World, label: String, patrol: PatrolKind, t: f32) -> Entity {
    let pos = eval_patrol_pos(&patrol, t);
    world
        .spawn((
            NameTag(label),
            EntityRole::Hazard,
            Transform3d {
                pos,
                rot: Quat::IDENTITY,
                scale: Vec3::ONE,
            },
            MeshVisual {
                shape: ShapeKind::Sentinel,
                half: Vec3::new(0.36, 0.36, 0.36),
                color: [0.98, 0.18, 0.30],
                accent: [1.0, 0.46, 0.20],
            },
            Hazard {
                patrol,
                radius: 0.36,
                spin: Vec3::new(0.7, 3.6, 0.5),
            },
        ))
        .id()
}

fn build_stage_blueprint(stage: u32) -> (Vec<(Vec3, bool)>, Vec<PatrolKind>) {
    let mut crystals: Vec<(Vec3, bool)> = Vec::new();
    let mut hazards: Vec<PatrolKind> = Vec::new();

    let tier = (stage.saturating_sub(1)) / 5;
    let spd = (1.0 + (tier as f32) * 0.18).min(1.85);
    let layout = if stage <= 5 {
        stage
    } else {
        2 + ((stage - 6) % 4)
    };

    match layout {
        1 => {
            // Stage 1: Prism Ring — 6 ring crystals + 1 elevated central emerald prism.
            for i in 0..6 {
                let a = (i as f32) * (TAU / 6.0);
                crystals.push((Vec3::new(a.cos() * 2.5, 0.72, a.sin() * 2.5 - 0.2), i % 2 == 1));
            }
            crystals.push((Vec3::new(0.0, 0.92, -0.2), true));
            hazards.push(PatrolKind::Orbital {
                center: Vec3::new(0.0, 0.38, -0.3),
                radius: 1.55,
                speed: 1.25 * spd,
                phase: -FRAC_PI_2,
            });
        }
        2 => {
            // Stage 2: Twin Sweep — 8 crystals in symmetrical wings + 2 opposing linear sweepers.
            let pts = [
                (-3.0, -2.6, false),
                (-1.5, -2.6, true),
                (1.5, -2.6, true),
                (3.0, -2.6, false),
                (-3.0, 1.0, true),
                (-1.4, -0.4, false),
                (1.4, -0.4, false),
                (3.0, 1.0, true),
            ];
            for (x, z, em) in pts {
                crystals.push((Vec3::new(x, 0.72, z), em));
            }
            hazards.push(PatrolKind::Linear {
                start: Vec3::new(-3.5, 0.38, 0.4),
                end: Vec3::new(3.5, 0.38, 0.4),
                speed: 1.35 * spd,
                phase: 0.0,
            });
            hazards.push(PatrolKind::Linear {
                start: Vec3::new(3.5, 0.38, -1.7),
                end: Vec3::new(-3.5, 0.38, -1.7),
                speed: 1.45 * spd,
                phase: 0.7,
            });
        }
        3 => {
            // Stage 3: Crossroads — 9 crystals forming an X + 4 corners, 3 dynamic sentinels.
            let pts = [
                (0.0, -0.4, true),
                (-1.8, -2.0, false),
                (1.8, -2.0, false),
                (-1.8, 1.2, false),
                (1.8, 1.2, false),
                (-3.3, -3.2, true),
                (3.3, -3.2, true),
                (-3.3, 2.4, true),
                (3.3, 2.4, true),
            ];
            for (x, z, em) in pts {
                crystals.push((Vec3::new(x, 0.72, z), em));
            }
            hazards.push(PatrolKind::Linear {
                start: Vec3::new(-3.6, 0.38, -0.4),
                end: Vec3::new(3.6, 0.38, -0.4),
                speed: 1.50 * spd,
                phase: 0.0,
            });
            hazards.push(PatrolKind::Linear {
                start: Vec3::new(0.0, 0.38, -3.6),
                end: Vec3::new(0.0, 0.38, 1.5),
                speed: 1.35 * spd,
                phase: -FRAC_PI_2,
            });
            hazards.push(PatrolKind::Orbital {
                center: Vec3::new(0.0, 0.38, -0.4),
                radius: 2.65,
                speed: -1.15 * spd,
                phase: -FRAC_PI_2,
            });
        }
        4 => {
            // Stage 4: Orbit Vault — dual concentric crystal rings + counter-rotating orbitals.
            for i in 0..4 {
                let a = (i as f32) * FRAC_PI_2 + 0.4;
                crystals.push((Vec3::new(a.cos() * 1.35, 0.76, a.sin() * 1.35 - 0.3), true));
            }
            for i in 0..6 {
                let a = (i as f32) * (TAU / 6.0);
                crystals.push((Vec3::new(a.cos() * 3.15, 0.72, a.sin() * 3.15 - 0.3), false));
            }
            hazards.push(PatrolKind::Orbital {
                center: Vec3::new(0.0, 0.38, -0.3),
                radius: 1.9,
                speed: 1.45 * spd,
                phase: -FRAC_PI_2,
            });
            hazards.push(PatrolKind::Orbital {
                center: Vec3::new(0.0, 0.38, -0.3),
                radius: 3.1,
                speed: -1.15 * spd,
                phase: PI * 0.75,
            });
            hazards.push(PatrolKind::Linear {
                start: Vec3::new(-3.4, 0.38, -3.2),
                end: Vec3::new(3.4, 0.38, 0.8),
                speed: 1.25 * spd,
                phase: -FRAC_PI_2,
            });
        }
        _ => {
            // Stage 5: Sentinel Matrix — 12 luminous grid prisms + 4 weaving sentinels.
            for ix in 0..4 {
                for iz in 0..3 {
                    let x = -3.0 + (ix as f32) * 2.0;
                    let z = -3.0 + (iz as f32) * 2.1;
                    crystals.push((Vec3::new(x, 0.72, z), (ix + iz) % 2 == 0));
                }
            }
            hazards.push(PatrolKind::Linear {
                start: Vec3::new(-3.7, 0.38, -2.0),
                end: Vec3::new(3.7, 0.38, -2.0),
                speed: 1.55 * spd,
                phase: 0.0,
            });
            hazards.push(PatrolKind::Linear {
                start: Vec3::new(3.7, 0.38, 0.2),
                end: Vec3::new(-3.7, 0.38, 0.2),
                speed: 1.60 * spd,
                phase: 0.4,
            });
            hazards.push(PatrolKind::Linear {
                start: Vec3::new(-2.0, 0.38, -3.6),
                end: Vec3::new(-2.0, 0.38, 1.8),
                speed: 1.40 * spd,
                phase: -FRAC_PI_2,
            });
            hazards.push(PatrolKind::Linear {
                start: Vec3::new(2.0, 0.38, -3.6),
                end: Vec3::new(2.0, 0.38, 1.8),
                speed: 1.40 * spd,
                phase: -FRAC_PI_2,
            });
        }
    }

    // Endless loop bonus sentinel for stage 6+.
    if stage >= 6 {
        hazards.push(PatrolKind::Orbital {
            center: Vec3::new(0.0, 0.38, -0.5),
            radius: 2.25,
            speed: 1.55 * spd,
            phase: -FRAC_PI_2,
        });
    }

    (crystals, hazards)
}

fn populate_stage_world(world: &mut World, stage: u32, elapsed: f32, grace_invuln: f32) -> u32 {
    world.clear_entities();
    spawn_platform_entities(world);
    spawn_player_entity(world, grace_invuln);

    let (crystals, hazards) = build_stage_blueprint(stage);
    for (idx, (pos, emerald)) in crystals.iter().enumerate() {
        spawn_crystal_entity(
            world,
            format!("crystal_{}", idx + 1),
            *pos,
            *emerald,
            (idx as f32) * 0.72,
        );
    }
    for (idx, patrol) in hazards.iter().enumerate() {
        spawn_hazard_entity(world, format!("sentinel_{}", idx + 1), *patrol, elapsed);
    }

    let count = crystals.len() as u32;
    if let Some(mut sess) = world.get_resource_mut::<GameSession>() {
        sess.stage = stage;
        sess.crystals_left = count;
        sess.stage_clear_pending = false;
        sess.stats_dirty = true;
    }
    count
}

// ---------------------------------------------------------------------------
// Headless Decoupled Simulation Engine (`PrismOrbitSim`)
// ---------------------------------------------------------------------------

struct PrismOrbitSim {
    world: World,
    schedule: Schedule,
    elapsed: f64,
    spawn_counter: u32,
    cam_yaw: f32,
    cam_pitch: f32,
    cam_zoom: f32,
    mesh_dirty: bool,
}

impl PrismOrbitSim {
    fn new() -> Self {
        let mut world = World::new();
        world.insert_resource(SimClock::default());
        world.insert_resource(InputState::default());
        world.insert_resource(GameSession::default());
        world.insert_resource(EventOutbox::default());

        let mut schedule = Schedule::default();
        schedule.add_systems(
            (
                player_control_system,
                crystal_anim_system,
                hazard_patrol_system,
                collision_system,
                particle_system,
                bounce_physics_system,
            )
                .chain(),
        );

        populate_stage_world(&mut world, 1, 0.0, 0.0);

        Self {
            world,
            schedule,
            elapsed: 0.0,
            spawn_counter: 0,
            cam_yaw: DEFAULT_CAM_YAW,
            cam_pitch: DEFAULT_CAM_PITCH,
            cam_zoom: DEFAULT_CAM_ZOOM,
            mesh_dirty: true,
        }
    }

    fn session(&self) -> &GameSession {
        self.world.resource::<GameSession>()
    }

    fn is_paused(&self) -> bool {
        self.session().state == GameState::Paused
    }

    fn set_paused(&mut self, paused: bool) -> bool {
        let mut sess = self.world.resource_mut::<GameSession>();
        if sess.state == GameState::GameOver {
            return false;
        }
        sess.state = if paused {
            GameState::Paused
        } else {
            GameState::Playing
        };
        sess.stats_dirty = true;
        paused
    }

    fn toggle_pause(&mut self) -> bool {
        let next = !self.is_paused();
        self.set_paused(next)
    }

    fn reset_game(&mut self, stage: Option<u32>) {
        let target_stage = stage.unwrap_or(1).max(1);
        self.elapsed = 0.0;
        self.spawn_counter = 0;
        {
            let mut clk = self.world.resource_mut::<SimClock>();
            clk.dt = 0.0;
            clk.elapsed = 0.0;
        }
        {
            let mut sess = self.world.resource_mut::<GameSession>();
            sess.stage = target_stage;
            sess.score = 0;
            sess.hearts = MAX_HEARTS;
            sess.combo = 0;
            sess.combo_timer = 0.0;
            sess.state = GameState::Playing;
            sess.stage_clear_pending = false;
            sess.stats_dirty = true;
        }
        {
            let mut inp = self.world.resource_mut::<InputState>();
            inp.jump_pressed = false;
        }
        self.world.resource_mut::<EventOutbox>().events.clear();
        populate_stage_world(&mut self.world, target_stage, 0.0, 0.0);
        self.mesh_dirty = true;
    }

    fn clear_held_inputs(&mut self) {
        let mut inp = self.world.resource_mut::<InputState>();
        inp.up = false;
        inp.down = false;
        inp.left = false;
        inp.right = false;
        inp.dpad_up = false;
        inp.dpad_down = false;
        inp.dpad_left = false;
        inp.dpad_right = false;
        inp.stick_x = 0.0;
        inp.stick_y = 0.0;
        inp.jump_pressed = false;
    }

    fn handle_key(&mut self, code: u32, down: bool, is_repeat: bool) {
        match code {
            EGFX_KEY_UP | EGFX_KEY_W => self.world.resource_mut::<InputState>().up = down,
            EGFX_KEY_DOWN | EGFX_KEY_S => self.world.resource_mut::<InputState>().down = down,
            EGFX_KEY_LEFT | EGFX_KEY_A => self.world.resource_mut::<InputState>().left = down,
            EGFX_KEY_RIGHT | EGFX_KEY_D => self.world.resource_mut::<InputState>().right = down,
            EGFX_KEY_SPACE if down && !is_repeat => {
                if self.session().state == GameState::GameOver {
                    self.reset_game(Some(1));
                } else if self.session().state == GameState::Playing {
                    self.world.resource_mut::<InputState>().jump_pressed = true;
                }
            }
            EGFX_KEY_R if down && !is_repeat => {
                self.reset_game(Some(1));
            }
            EGFX_KEY_P if down && !is_repeat => {
                self.toggle_pause();
            }
            _ => {}
        }
    }

    fn handle_gamepad_button(&mut self, btn: u32, down: bool) {
        match btn {
            EGFX_GP_BTN_DPAD_UP => self.world.resource_mut::<InputState>().dpad_up = down,
            EGFX_GP_BTN_DPAD_DOWN => self.world.resource_mut::<InputState>().dpad_down = down,
            EGFX_GP_BTN_DPAD_LEFT => self.world.resource_mut::<InputState>().dpad_left = down,
            EGFX_GP_BTN_DPAD_RIGHT => self.world.resource_mut::<InputState>().dpad_right = down,
            EGFX_GP_BTN_L1 => self.world.resource_mut::<InputState>().zoom_out = down,
            EGFX_GP_BTN_R1 => self.world.resource_mut::<InputState>().zoom_in = down,
            EGFX_GP_BTN_SOUTH if down => {
                if self.session().state == GameState::GameOver {
                    self.reset_game(Some(1));
                } else if self.session().state == GameState::Playing {
                    self.world.resource_mut::<InputState>().jump_pressed = true;
                }
            }
            EGFX_GP_BTN_WEST if down => {
                self.reset_game(Some(1));
            }
            EGFX_GP_BTN_NORTH | EGFX_GP_BTN_R3 if down => {
                self.cam_yaw = DEFAULT_CAM_YAW;
                self.cam_pitch = DEFAULT_CAM_PITCH;
                self.cam_zoom = DEFAULT_CAM_ZOOM;
            }
            EGFX_GP_BTN_START if down => {
                if self.session().state == GameState::GameOver {
                    self.reset_game(Some(1));
                } else {
                    self.toggle_pause();
                }
            }
            _ => {}
        }
    }

    fn handle_gamepad_axis(&mut self, axis: u32, val: f32) {
        let mut inp = self.world.resource_mut::<InputState>();
        match axis {
            EGFX_GP_AXIS_LEFT_X => inp.stick_x = val.clamp(-1.0, 1.0),
            EGFX_GP_AXIS_LEFT_Y => inp.stick_y = val.clamp(-1.0, 1.0),
            EGFX_GP_AXIS_RIGHT_X => inp.cam_stick_x = val.clamp(-1.0, 1.0),
            EGFX_GP_AXIS_RIGHT_Y => inp.cam_stick_y = val.clamp(-1.0, 1.0),
            _ => {}
        }
    }

    fn step(&mut self, dt: f32) {
        if self.is_paused() {
            return;
        }
        let dt = dt.clamp(0.0, 0.05);
        {
            let inp = self.world.resource::<InputState>();
            if inp.cam_stick_x.abs() > 0.15 {
                self.cam_yaw += inp.cam_stick_x * 2.4 * dt;
            }
            if inp.cam_stick_y.abs() > 0.15 {
                self.cam_pitch = (self.cam_pitch + inp.cam_stick_y * 1.6 * dt).clamp(0.12, 1.18);
            }
            if inp.zoom_in && !inp.zoom_out {
                self.cam_zoom = (self.cam_zoom * (1.0 - 1.1 * dt)).clamp(0.45, 2.8);
            } else if inp.zoom_out && !inp.zoom_in {
                self.cam_zoom = (self.cam_zoom * (1.0 + 1.1 * dt)).clamp(0.45, 2.8);
            }
        }
        self.elapsed += dt as f64;
        let el = self.elapsed as f32;
        {
            let mut clk = self.world.resource_mut::<SimClock>();
            clk.dt = dt;
            clk.elapsed = el;
        }
        self.world.resource_mut::<InputState>().cam_yaw = self.cam_yaw;
        self.schedule.run(&mut self.world);

        // Advance stage cleanly when the final crystal on the board has been collected.
        let cleared = self.world.resource::<GameSession>().stage_clear_pending;
        if cleared {
            let (next_stage, new_score, new_hearts) = {
                let mut sess = self.world.resource_mut::<GameSession>();
                sess.stage_clear_pending = false;
                let prev = sess.stage;
                sess.stage += 1;
                sess.score += 250 * (prev as i64);
                sess.hearts = (sess.hearts + 1).min(MAX_HEARTS);
                sess.stats_dirty = true;
                (sess.stage, sess.score, sess.hearts)
            };
            let crystals = populate_stage_world(&mut self.world, next_stage, el, 0.85);
            // Celebratory particle burst around player spawn.
            for i in 0..14 {
                let a = (i as f32) * (TAU / 14.0);
                let col = if i % 2 == 0 {
                    [0.20, 0.94, 1.0]
                } else {
                    [1.0, 0.85, 0.22]
                };
                self.world.spawn((
                    NameTag(format!("clear_fx_{i}")),
                    EntityRole::Particle,
                    Transform3d {
                        pos: PLAYER_SPAWN + Vec3::new(0.0, 0.4, 0.0),
                        rot: Quat::IDENTITY,
                        scale: Vec3::ONE,
                    },
                    MeshVisual {
                        shape: ShapeKind::Box,
                        half: Vec3::splat(0.12),
                        color: col,
                        accent: col,
                    },
                    Particle3d {
                        vel: Vec3::new(a.cos() * 3.8, 4.4 + ((i % 3) as f32) * 0.6, a.sin() * 3.8),
                        age: 0.0,
                        lifetime: 0.62,
                        spin: Vec3::new(5.0, 6.5, 4.0),
                        base_scale: 1.0,
                    },
                ));
            }
            self.world.resource_mut::<EventOutbox>().events.push(GameEvent::StageClear {
                stage: next_stage,
                score: new_score,
                hearts: new_hearts,
                crystals,
            });
        }
        self.mesh_dirty = true;
    }

    fn drain_events(&mut self) -> Vec<GameEvent> {
        let mut outbox = self.world.resource_mut::<EventOutbox>();
        std::mem::take(&mut outbox.events)
    }

    fn take_stats_dirty(&mut self) -> bool {
        let mut sess = self.world.resource_mut::<GameSession>();
        let d = sess.stats_dirty;
        sess.stats_dirty = false;
        d
    }

    fn spawn_cube(&mut self, x: f32, y: f32, z: f32, half: f32, color: [f32; 3]) -> i64 {
        self.spawn_counter += 1;
        let label = format!("cube_{}", self.spawn_counter);
        let id = self
            .world
            .spawn((
                NameTag(label),
                EntityRole::Cube,
                Transform3d {
                    pos: Vec3::new(
                        x.clamp(-ARENA_PLAY_HALF, ARENA_PLAY_HALF),
                        y.clamp(0.3, 6.0),
                        z.clamp(-ARENA_PLAY_HALF, ARENA_PLAY_HALF),
                    ),
                    rot: Quat::IDENTITY,
                    scale: Vec3::ONE,
                },
                MeshVisual {
                    shape: ShapeKind::Box,
                    half: Vec3::splat(half.clamp(0.1, 1.5)),
                    color,
                    accent: color,
                },
                DynamicBody {
                    vel: Vec3::new(0.0, 1.2, 0.0),
                },
            ))
            .id()
            .index() as i64;
        self.world.resource_mut::<GameSession>().stats_dirty = true;
        self.mesh_dirty = true;
        id
    }

    fn spawn_crystal(&mut self, x: f32, y: f32, z: f32) -> i64 {
        self.spawn_counter += 1;
        let label = format!("live_crystal_{}", self.spawn_counter);
        let emerald = self.spawn_counter % 2 == 0;
        let phase = (self.spawn_counter as f32) * 0.65;
        let ent = spawn_crystal_entity(&mut self.world, label, Vec3::new(x, y, z), emerald, phase);
        let count = self.count_crystals();
        let mut sess = self.world.resource_mut::<GameSession>();
        sess.crystals_left = count;
        sess.stats_dirty = true;
        self.mesh_dirty = true;
        ent.index() as i64
    }

    fn spawn_hazard(&mut self, x: f32, z: f32, speed: f32) -> i64 {
        self.spawn_counter += 1;
        let label = format!("live_sentinel_{}", self.spawn_counter);
        let cx = x.clamp(-ARENA_PLAY_HALF + 0.6, ARENA_PLAY_HALF - 0.6);
        let cz = z.clamp(-ARENA_PLAY_HALF + 0.6, ARENA_PLAY_HALF - 0.6);
        let span = 1.6f32;
        let patrol = PatrolKind::Linear {
            start: Vec3::new((cx - span).max(-ARENA_PLAY_HALF), 0.38, cz),
            end: Vec3::new((cx + span).min(ARENA_PLAY_HALF), 0.38, cz),
            speed: speed.clamp(0.3, 4.0),
            phase: 0.0,
        };
        let ent = spawn_hazard_entity(&mut self.world, label, patrol, self.elapsed as f32);
        self.world.resource_mut::<GameSession>().stats_dirty = true;
        self.mesh_dirty = true;
        ent.index() as i64
    }

    fn count_crystals(&mut self) -> u32 {
        let mut q = self.world.query_filtered::<Entity, With<Crystal>>();
        q.iter(&self.world).count() as u32
    }

    fn entity_count(&self) -> usize {
        self.world.entities().len() as usize
    }

    fn build_mesh(&mut self, verts: &mut Vec<MeshVertex>, indices: &mut Vec<u32>) {
        verts.clear();
        indices.clear();
        let mut q = self.world.query::<(&Transform3d, &MeshVisual)>();
        for (tr, vis) in q.iter(&self.world) {
            push_visual(verts, indices, tr, vis);
        }
        self.mesh_dirty = false;
    }

    fn inspect_text(&mut self) -> String {
        let crystals_left = self.count_crystals();
        let entities = self.entity_count();
        let (stage, score, hearts, state_str) = {
            let s = self.session();
            (s.stage, s.score, s.hearts, s.state.as_str())
        };
        let mut rows: Vec<(u8, u32, String)> = Vec::new();
        let mut q = self
            .world
            .query::<(Entity, &EntityRole, &NameTag, &Transform3d, &MeshVisual)>();
        for (ent, role, name, tr, vis) in q.iter(&self.world) {
            let line = format!(
                "#{:<3} [{:<8}] {:<16} pos=({:+.2},{:+.2},{:+.2}) size={:.2} rgb=({:.2},{:.2},{:.2})\n",
                ent.index(),
                role.as_str(),
                name.0,
                tr.pos.x,
                tr.pos.y,
                tr.pos.z,
                vis.half.x * 2.0,
                vis.color[0],
                vis.color[1],
                vis.color[2],
            );
            rows.push((role.sort_key(), ent.index(), line));
        }
        rows.sort_by_key(|(rk, idx, _)| (*rk, *idx));

        let mut out = format!(
            "Prism Orbit · Stage {stage} | State: {state_str} | Score: {score} | Hearts: {hearts}/{MAX_HEARTS} | Crystals: {crystals_left} | Entities: {entities}\n"
        );
        out.push_str("--------------------------------------------------------------------------------------------\n");
        for (_, _, line) in rows {
            out.push_str(&line);
        }
        out
    }

    fn stats_text(&mut self, adapter: &str, fps: f64, frames: u64, w: u32, h: u32) -> String {
        let crystals = self.count_crystals();
        let entities = self.entity_count();
        let s = self.session();
        format!(
            "adapter={adapter}\nstage={}\nscore={}\nhearts={}\ncrystals={crystals}\ncombo={}\nstate={}\nentities={entities}\npaused={}\nfps={fps:.1}\nframes={frames}\nwidth={w}\nheight={h}\n",
            s.stage,
            s.score,
            s.hearts,
            s.combo,
            s.state.as_str(),
            if s.state == GameState::Paused { 1 } else { 0 },
        )
    }
}

// ---------------------------------------------------------------------------
// Lock-Safe Input Inbox (OS Event Thread -> GPU Presentation Thread)
// ---------------------------------------------------------------------------

#[derive(Default)]
struct InputInbox {
    dragging: bool,
    last_mx: f64,
    last_my: f64,
    cam_dyaw: f32,
    cam_dpitch: f32,
    cam_zoom_mul: f32,
    key_events: Vec<(u32, bool, bool)>,
    gp_buttons: Vec<(u32, bool)>,
    gp_axes: Vec<(u32, f32)>,
    focus_lost: bool,
}

impl InputInbox {
    fn new() -> Self {
        Self {
            cam_zoom_mul: 1.0,
            ..Self::default()
        }
    }

    fn drain_into(&mut self, sim: &mut PrismOrbitSim) -> bool {
        let mut changed = false;
        if self.focus_lost {
            sim.clear_held_inputs();
            self.focus_lost = false;
            changed = true;
        }
        if self.cam_dyaw.abs() > 1e-6 || self.cam_dpitch.abs() > 1e-6 {
            sim.cam_yaw += self.cam_dyaw;
            sim.cam_pitch = (sim.cam_pitch + self.cam_dpitch).clamp(0.12, 1.18);
            self.cam_dyaw = 0.0;
            self.cam_dpitch = 0.0;
            changed = true;
        }
        if (self.cam_zoom_mul - 1.0).abs() > 1e-6 {
            sim.cam_zoom = (sim.cam_zoom * self.cam_zoom_mul).clamp(0.45, 2.8);
            self.cam_zoom_mul = 1.0;
            changed = true;
        }
        for (code, down, repeat) in self.key_events.drain(..) {
            sim.handle_key(code, down, repeat);
            changed = true;
        }
        for (btn, down) in self.gp_buttons.drain(..) {
            sim.handle_gamepad_button(btn, down);
            changed = true;
        }
        for (axis, val) in self.gp_axes.drain(..) {
            sim.handle_gamepad_axis(axis, val);
            changed = true;
        }
        changed
    }
}

// ---------------------------------------------------------------------------
// Zero-Copy WGPU Surface Host (`BevyState` + `BevyCtx`)
// ---------------------------------------------------------------------------

struct BevyState {
    gpu: Arc<GpuShared>,
    surface: wgpu::Surface<'static>,
    config: wgpu::SurfaceConfiguration,
    configured: bool,
    mesh3d: Mesh3dRenderer,
    sim: PrismOrbitSim,
    verts_scratch: Vec<MeshVertex>,
    idx_scratch: Vec<u32>,

    last_time: f64,
    frames: u64,
    fps_win_start: f64,
    fps_win_frames: u32,
    measured_fps: f64,
    needs_once: bool,
}

unsafe impl Send for BevyState {}

struct BevyCtx {
    surf: *mut EgfxSurface,
    host: *const EgfxHostApi,
    paused_flag: AtomicBool,
    inbox_dirty: AtomicBool,
    inbox: Mutex<InputInbox>,
    inner: Mutex<BevyState>,
}

unsafe impl Send for BevyCtx {}
unsafe impl Sync for BevyCtx {}

impl BevyState {
    fn ensure_configured(&mut self, w: u32, h: u32) {
        let w = w.max(1);
        let h = h.max(1);
        if !self.configured || self.config.width != w || self.config.height != h {
            self.config.width = w;
            self.config.height = h;
            self.surface.configure(&self.gpu.device, &self.config);
            self.configured = true;
        }
    }

    fn sync_ecs_mesh(&mut self) {
        self.sim.build_mesh(&mut self.verts_scratch, &mut self.idx_scratch);
        if !self.verts_scratch.is_empty() && !self.idx_scratch.is_empty() {
            self.mesh3d.set_mesh(
                &self.gpu.device,
                &self.gpu.queue,
                &self.verts_scratch,
                &self.idx_scratch,
            );
        }
    }

    fn render_3d(
        &mut self,
        enc: &mut wgpu::CommandEncoder,
        view: &wgpu::TextureView,
        w: u32,
        h: u32,
        grab: bool,
    ) {
        let dist = 12.2 / self.sim.cam_zoom.clamp(0.45, 2.8);
        let ay = self.sim.cam_yaw;
        let ap = (self.sim.cam_pitch + 0.34).clamp(0.22, 1.38);
        let eye = [
            dist * ap.cos() * ay.sin(),
            dist * ap.sin(),
            dist * ap.cos() * ay.cos(),
        ];
        let proj = mat4_perspective(
            45.0f32.to_radians(),
            (w.max(1) as f32) / (h.max(1) as f32),
            0.1,
            120.0,
        );
        let vmat = mat4_look_at(eye, [0.0, 0.15, 0.0], [0.0, 1.0, 0.0]);
        let u = MeshUniforms {
            view_proj: mat4_mul(proj, vmat),
            model: mat4_trs([0.0, 0.0, 0.0], 0.0, 0.0, [1.0, 1.0, 1.0]),
            light_dir: [0.48, 0.90, 0.38, 0.0],
            cam_pos: [eye[0], eye[1], eye[2], 1.0],
        };
        self.gpu
            .queue
            .write_buffer(&self.mesh3d.uniform_buf, 0, bytemuck::bytes_of(&u));
        self.mesh3d.ensure_depth(&self.gpu.device, w, h);
        let dview = self.mesh3d.depth_view.as_ref().unwrap();
        let pipe = if grab {
            &self.mesh3d.grab_pipeline
        } else {
            &self.mesh3d.screen_pipeline
        };
        let bg = if self.sim.session().state == GameState::GameOver {
            wgpu::Color {
                r: 0.095,
                g: 0.025,
                b: 0.055,
                a: 1.0,
            }
        } else {
            wgpu::Color {
                r: 0.032,
                g: 0.050,
                b: 0.105,
                a: 1.0,
            }
        };
        let mut rp = enc.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("egfx-bevy 3d pass"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view,
                resolve_target: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(bg),
                    store: wgpu::StoreOp::Store,
                },
            })],
            depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                view: dview,
                depth_ops: Some(wgpu::Operations {
                    load: wgpu::LoadOp::Clear(1.0),
                    store: wgpu::StoreOp::Store,
                }),
                stencil_ops: None,
            }),
            timestamp_writes: None,
            occlusion_query_set: None,
        });
        rp.set_pipeline(pipe);
        rp.set_bind_group(0, &self.mesh3d.bind_group, &[]);
        rp.set_vertex_buffer(0, self.mesh3d.vbuf.slice(..));
        rp.set_index_buffer(self.mesh3d.ibuf.slice(..), wgpu::IndexFormat::Uint32);
        rp.draw_indexed(0..self.mesh3d.index_count, 0, 0..1);
    }
}

struct StatsPacket {
    fps: f64,
    entities: i64,
    paused: bool,
    stage: i64,
    score: i64,
    hearts: i64,
    crystals: i64,
    combo: i64,
    state: &'static str,
}

unsafe fn host_now_sec(host: *const EgfxHostApi) -> f64 {
    if !host.is_null() {
        (*host).now_sec.map(|f| f()).unwrap_or(0.0)
    } else {
        0.0
    }
}

unsafe fn host_request_redraw(host: *const EgfxHostApi, surf: *mut EgfxSurface) {
    if !host.is_null() && !surf.is_null() {
        if let Some(f) = (*host).request_redraw {
            f(surf);
        }
    }
}

unsafe fn host_emit_stats(host: *const EgfxHostApi, surf: *mut EgfxSurface, p: &StatsPacket) {
    if host.is_null() || surf.is_null() {
        return;
    }
    let Some(emit) = (*host).emit_event else {
        return;
    };
    let kvs = [
        EgfxKv {
            key: b"fps\0".as_ptr() as *const c_char,
            value: EgfxVal { kind: EGFX_VAL_DOUBLE, owned: false, as_val: EgfxValUnion { d: p.fps } },
        },
        EgfxKv {
            key: b"entities\0".as_ptr() as *const c_char,
            value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: p.entities } },
        },
        EgfxKv {
            key: b"paused\0".as_ptr() as *const c_char,
            value: EgfxVal { kind: EGFX_VAL_BOOL, owned: false, as_val: EgfxValUnion { b: p.paused } },
        },
        EgfxKv {
            key: b"stage\0".as_ptr() as *const c_char,
            value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: p.stage } },
        },
        EgfxKv {
            key: b"score\0".as_ptr() as *const c_char,
            value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: p.score } },
        },
        EgfxKv {
            key: b"hearts\0".as_ptr() as *const c_char,
            value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: p.hearts } },
        },
        EgfxKv {
            key: b"crystals\0".as_ptr() as *const c_char,
            value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: p.crystals } },
        },
        EgfxKv {
            key: b"combo\0".as_ptr() as *const c_char,
            value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: p.combo } },
        },
        EgfxKv {
            key: b"state\0".as_ptr() as *const c_char,
            value: EgfxVal {
                kind: EGFX_VAL_STRING,
                owned: false,
                as_val: EgfxValUnion {
                    s: EgfxStrSlice {
                        ptr: p.state.as_ptr() as *const c_char,
                        len: p.state.len(),
                    },
                },
            },
        },
    ];
    emit(surf, b"stats\0".as_ptr() as *const c_char, kvs.as_ptr(), kvs.len());
}

unsafe fn host_emit_game_events(
    host: *const EgfxHostApi,
    surf: *mut EgfxSurface,
    events: &[GameEvent],
) {
    if host.is_null() || surf.is_null() || events.is_empty() {
        return;
    }
    let Some(emit) = (*host).emit_event else {
        return;
    };
    for ev in events {
        match *ev {
            GameEvent::CrystalCollected {
                score,
                combo,
                crystals,
                stage,
            } => {
                let kvs = [
                    EgfxKv {
                        key: b"score\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: score } },
                    },
                    EgfxKv {
                        key: b"combo\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: combo as i64 } },
                    },
                    EgfxKv {
                        key: b"crystals\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: crystals as i64 } },
                    },
                    EgfxKv {
                        key: b"stage\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: stage as i64 } },
                    },
                ];
                emit(
                    surf,
                    b"crystal-collected\0".as_ptr() as *const c_char,
                    kvs.as_ptr(),
                    kvs.len(),
                );
            }
            GameEvent::StageClear {
                stage,
                score,
                hearts,
                crystals,
            } => {
                let kvs = [
                    EgfxKv {
                        key: b"stage\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: stage as i64 } },
                    },
                    EgfxKv {
                        key: b"score\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: score } },
                    },
                    EgfxKv {
                        key: b"hearts\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: hearts as i64 } },
                    },
                    EgfxKv {
                        key: b"crystals\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: crystals as i64 } },
                    },
                ];
                emit(
                    surf,
                    b"stage-clear\0".as_ptr() as *const c_char,
                    kvs.as_ptr(),
                    kvs.len(),
                );
            }
            GameEvent::PlayerHurt {
                hearts,
                score,
                gameover,
            } => {
                let kvs = [
                    EgfxKv {
                        key: b"hearts\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: hearts as i64 } },
                    },
                    EgfxKv {
                        key: b"score\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_INT, owned: false, as_val: EgfxValUnion { i: score } },
                    },
                    EgfxKv {
                        key: b"gameover\0".as_ptr() as *const c_char,
                        value: EgfxVal { kind: EGFX_VAL_BOOL, owned: false, as_val: EgfxValUnion { b: gameover } },
                    },
                ];
                emit(
                    surf,
                    b"player-hurt\0".as_ptr() as *const c_char,
                    kvs.as_ptr(),
                    kvs.len(),
                );
            }
        }
    }
}

fn make_stats_packet(st: &mut BevyState) -> StatsPacket {
    let crystals = st.sim.count_crystals() as i64;
    let entities = st.sim.entity_count() as i64;
    let s = st.sim.session();
    StatsPacket {
        fps: st.measured_fps,
        entities,
        paused: s.state == GameState::Paused,
        stage: s.stage as i64,
        score: s.score,
        hearts: s.hearts as i64,
        crystals,
        combo: s.combo as i64,
        state: s.state.as_str(),
    }
}

// ---------------------------------------------------------------------------
// EGFX Provider ABI v3 Callbacks
// ---------------------------------------------------------------------------

unsafe extern "C" fn bevy_create(
    surf: *mut EgfxSurface,
    host: *const EgfxHostApi,
    _gpu_desc: *const EgfxGpuDesc,
    _init_args: *const c_char,
) -> *mut c_void {
    if surf.is_null() || host.is_null() {
        return std::ptr::null_mut();
    }
    let Some(gpu) = get_shared_gpu() else {
        return std::ptr::null_mut();
    };
    let mut raw: EgfxRawWindowHandle = std::mem::zeroed();
    let Some(get_raw) = (*host).get_raw_handle else {
        return std::ptr::null_mut();
    };
    if !get_raw(surf, &mut raw) {
        return std::ptr::null_mut();
    }
    let Ok(surface) = create_surface_from_egfx(&gpu.instance, &raw) else {
        return std::ptr::null_mut();
    };
    let caps = surface.get_capabilities(&gpu.adapter);
    if caps.formats.is_empty() {
        return std::ptr::null_mut();
    }
    let screen_format = caps
        .formats
        .iter()
        .copied()
        .find(|f| *f == wgpu::TextureFormat::Bgra8Unorm)
        .or_else(|| caps.formats.iter().copied().find(|f| *f == wgpu::TextureFormat::Rgba8Unorm))
        .unwrap_or(caps.formats[0]);
    let alpha_mode = caps
        .alpha_modes
        .iter()
        .copied()
        .find(|m| *m == wgpu::CompositeAlphaMode::PreMultiplied)
        .or_else(|| caps.alpha_modes.iter().copied().find(|m| *m == wgpu::CompositeAlphaMode::Opaque))
        .unwrap_or(caps.alpha_modes[0]);
    let present_mode = select_present_mode(&caps.present_modes);
    let config = wgpu::SurfaceConfiguration {
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
        format: screen_format,
        width: 1,
        height: 1,
        present_mode,
        desired_maximum_frame_latency: 2,
        alpha_mode,
        view_formats: vec![],
    };

    let sim = PrismOrbitSim::new();
    let mesh3d = Mesh3dRenderer::new(&gpu.device, screen_format);
    let now = host_now_sec(host);
    let mut st = BevyState {
        gpu,
        surface,
        config,
        configured: false,
        mesh3d,
        sim,
        verts_scratch: Vec::with_capacity(4096),
        idx_scratch: Vec::with_capacity(6144),
        last_time: now,
        frames: 0,
        fps_win_start: now,
        fps_win_frames: 0,
        measured_fps: 0.0,
        needs_once: true,
    };
    st.sync_ecs_mesh();
    Box::into_raw(Box::new(BevyCtx {
        surf,
        host,
        paused_flag: AtomicBool::new(false),
        inbox_dirty: AtomicBool::new(false),
        inbox: Mutex::new(InputInbox::new()),
        inner: Mutex::new(st),
    })) as *mut c_void
}

unsafe extern "C" fn bevy_resize(user: *mut c_void, phys_w: c_int, phys_h: c_int, _scale: f64) {
    if user.is_null() || phys_w <= 0 || phys_h <= 0 {
        return;
    }
    let ctx = &*(user as *const BevyCtx);
    if let Ok(mut st) = ctx.inner.lock() {
        st.ensure_configured(phys_w as u32, phys_h as u32);
        st.needs_once = true;
    }
}

unsafe extern "C" fn bevy_needs_redraw(user: *mut c_void) -> bool {
    if user.is_null() {
        return false;
    }
    let ctx = &*(user as *const BevyCtx);
    if ctx.inbox_dirty.load(Ordering::Acquire) {
        return true;
    }
    ctx.inner
        .lock()
        .map(|st| !st.sim.is_paused() || st.needs_once || st.sim.mesh_dirty)
        .unwrap_or(false)
}

unsafe extern "C" fn bevy_render(
    user: *mut c_void,
    phys_w: c_int,
    phys_h: c_int,
    visible: bool,
) -> bool {
    if user.is_null() {
        return false;
    }
    let ctx = &*(user as *const BevyCtx);
    let now = host_now_sec(ctx.host);

    let (events, stats_pkt) = {
        let Ok(mut st) = ctx.inner.lock() else {
            return false;
        };
        if let Ok(mut inbox) = ctx.inbox.lock() {
            ctx.inbox_dirty.store(false, Ordering::Release);
            if inbox.drain_into(&mut st.sim) {
                st.needs_once = true;
            }
        }
        ctx.paused_flag.store(st.sim.is_paused(), Ordering::Relaxed);

        if !visible || phys_w <= 0 || phys_h <= 0 {
            st.last_time = now;
            return true;
        }
        let dt = (now - st.last_time).clamp(0.0, 0.05) as f32;
        st.last_time = now;

        if !st.sim.is_paused() {
            st.sim.step(dt);
        }
        if st.sim.mesh_dirty {
            st.sync_ecs_mesh();
        }
        st.needs_once = false;

        st.ensure_configured(phys_w as u32, phys_h as u32);
        let frame = match st.surface.get_current_texture() {
            Ok(f) => f,
            Err(wgpu::SurfaceError::Outdated | wgpu::SurfaceError::Lost) => {
                st.configured = false;
                st.ensure_configured(phys_w as u32, phys_h as u32);
                match st.surface.get_current_texture() {
                    Ok(f) => f,
                    Err(_) => return false,
                }
            }
            Err(_) => return false,
        };
        let view = frame
            .texture
            .create_view(&wgpu::TextureViewDescriptor::default());
        let mut enc = st
            .gpu
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor {
                label: Some("egfx-bevy render"),
            });
        st.render_3d(&mut enc, &view, phys_w as u32, phys_h as u32, false);
        st.gpu.queue.submit(Some(enc.finish()));
        frame.present();

        st.frames += 1;
        st.fps_win_frames += 1;
        let win_dt = now - st.fps_win_start;
        let periodic = if win_dt >= 0.35 {
            st.measured_fps = (st.fps_win_frames as f64) / win_dt;
            st.fps_win_start = now;
            st.fps_win_frames = 0;
            true
        } else {
            false
        };
        let events = st.sim.drain_events();
        let dirty = st.sim.take_stats_dirty();
        let pkt = if periodic || dirty || !events.is_empty() {
            Some(make_stats_packet(&mut st))
        } else {
            None
        };
        (events, pkt)
    };

    // Emit all events strictly outside the surface mutex.
    host_emit_game_events(ctx.host, ctx.surf, &events);
    if let Some(pkt) = stats_pkt {
        host_emit_stats(ctx.host, ctx.surf, &pkt);
    }
    true
}

unsafe extern "C" fn bevy_grab_rgba(
    user: *mut c_void,
    w: c_int,
    h: c_int,
    dst_rgba: *mut u8,
) -> bool {
    if user.is_null() || dst_rgba.is_null() || w <= 0 || h <= 0 {
        return false;
    }
    let ctx = &*(user as *const BevyCtx);
    let Ok(mut st) = ctx.inner.lock() else {
        return false;
    };
    if let Ok(mut inbox) = ctx.inbox.lock() {
        inbox.drain_into(&mut st.sim);
    }
    if st.sim.mesh_dirty {
        st.sync_ecs_mesh();
    }
    let uw = w as u32;
    let uh = h as u32;
    let tex = st.gpu.device.create_texture(&wgpu::TextureDescriptor {
        label: Some("egfx-bevy grab rt"),
        size: wgpu::Extent3d {
            width: uw,
            height: uh,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
        view_formats: &[],
    });
    let view = tex.create_view(&wgpu::TextureViewDescriptor::default());
    let unpadded_bpr = uw * 4;
    let align = wgpu::COPY_BYTES_PER_ROW_ALIGNMENT;
    let padded_bpr = unpadded_bpr.div_ceil(align) * align;
    let staging = st.gpu.device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("egfx-bevy grab staging"),
        size: (padded_bpr as u64) * (uh as u64),
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    let mut enc = st
        .gpu
        .device
        .create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("egfx-bevy grab enc"),
        });
    st.render_3d(&mut enc, &view, uw, uh, true);
    enc.copy_texture_to_buffer(
        wgpu::TexelCopyTextureInfo {
            texture: &tex,
            mip_level: 0,
            origin: wgpu::Origin3d::ZERO,
            aspect: wgpu::TextureAspect::All,
        },
        wgpu::TexelCopyBufferInfo {
            buffer: &staging,
            layout: wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(padded_bpr),
                rows_per_image: Some(uh),
            },
        },
        wgpu::Extent3d {
            width: uw,
            height: uh,
            depth_or_array_layers: 1,
        },
    );
    st.gpu.queue.submit(Some(enc.finish()));
    let slice = staging.slice(..);
    let (tx, rx) = std::sync::mpsc::channel();
    slice.map_async(wgpu::MapMode::Read, move |res| {
        let _ = tx.send(res);
    });
    st.gpu.device.poll(wgpu::Maintain::Wait);
    if !matches!(rx.recv(), Ok(Ok(()))) {
        return false;
    }
    let dst = std::slice::from_raw_parts_mut(dst_rgba, (uw as usize) * (uh as usize) * 4);
    let mapped = slice.get_mapped_range();
    for y in 0..(uh as usize) {
        let s = y * (padded_bpr as usize);
        let d = y * (unpadded_bpr as usize);
        dst[d..d + (unpadded_bpr as usize)]
            .copy_from_slice(&mapped[s..s + (unpadded_bpr as usize)]);
    }
    drop(mapped);
    staging.unmap();
    true
}

unsafe extern "C" fn bevy_on_input(user: *mut c_void, ev: *const EgfxInputEvent) {
    if user.is_null() || ev.is_null() {
        return;
    }
    let ev = &*ev;
    let ctx = &*(user as *const BevyCtx);
    let mut wake_render = false;

    if let Ok(mut inbox) = ctx.inbox.lock() {
        match ev.ev_type {
            EGFX_EV_POINTER_DOWN if ev.code == 1 => {
                inbox.dragging = true;
                inbox.last_mx = ev.x;
                inbox.last_my = ev.y;
            }
            EGFX_EV_POINTER_UP | EGFX_EV_POINTER_LEAVE => {
                inbox.dragging = false;
            }
            EGFX_EV_FOCUS_OUT => {
                inbox.dragging = false;
                inbox.focus_lost = true;
            }
            EGFX_EV_POINTER_MOVE if inbox.dragging => {
                let dx = (ev.x - inbox.last_mx) as f32;
                let dy = (ev.y - inbox.last_my) as f32;
                inbox.last_mx = ev.x;
                inbox.last_my = ev.y;
                inbox.cam_dyaw += dx * 0.008;
                inbox.cam_dpitch += dy * 0.006;
                wake_render = true;
            }
            EGFX_EV_WHEEL => {
                let delta = (ev.dy as f32).clamp(-10.0, 10.0);
                inbox.cam_zoom_mul *= (delta * 0.04).exp();
                wake_render = true;
            }
            EGFX_EV_PINCH => {
                let mul = (1.0 + ev.dy as f32).clamp(0.7, 1.3);
                inbox.cam_zoom_mul *= mul;
                wake_render = true;
            }
            EGFX_EV_KEY_DOWN => {
                inbox.key_events.push((ev.code, true, ev.clicks != 0));
                if ev.code == EGFX_KEY_P || ev.code == EGFX_KEY_R || ev.code == EGFX_KEY_SPACE {
                    wake_render = true;
                }
            }
            EGFX_EV_KEY_UP => {
                inbox.key_events.push((ev.code, false, false));
            }
            EGFX_EV_GAMEPAD_BUTTON_DOWN => {
                inbox.gp_buttons.push((ev.code, true));
                if ev.code == EGFX_GP_BTN_START || ev.code == EGFX_GP_BTN_SOUTH {
                    wake_render = true;
                }
            }
            EGFX_EV_GAMEPAD_BUTTON_UP => {
                inbox.gp_buttons.push((ev.code, false));
            }
            EGFX_EV_GAMEPAD_AXIS => {
                inbox.gp_axes.push((ev.code, ev.x as f32));
            }
            _ => {}
        }
    }

    if wake_render {
        ctx.inbox_dirty.store(true, Ordering::Release);
        if ctx.paused_flag.load(Ordering::Relaxed) {
            host_request_redraw(ctx.host, ctx.surf);
        }
    }
}

unsafe extern "C" fn bevy_call(
    user: *mut c_void,
    method: *const c_char,
    args: *const EgfxVal,
    nargs: usize,
    out: *mut EgfxVal,
    err_buf: *mut c_char,
    err_cap: usize,
) -> bool {
    if user.is_null() || method.is_null() || out.is_null() {
        return false;
    }
    let Ok(m) = CStr::from_ptr(method).to_str() else {
        return false;
    };
    let ctx = &*(user as *const BevyCtx);
    let mut need_redraw = false;
    let mut emit_stats_pkt: Option<StatsPacket> = None;

    let ok = {
        let Ok(mut st) = ctx.inner.lock() else {
            write_err(err_buf, err_cap, "egfx-bevy mutex poisoned");
            return false;
        };
        match m {
            "spawn-box" | "spawn-cube" => {
                let x = arg_as_f64(args, nargs, 0).unwrap_or(0.0) as f32;
                let y = arg_as_f64(args, nargs, 1).unwrap_or(2.8) as f32;
                let z = arg_as_f64(args, nargs, 2).unwrap_or(0.0) as f32;
                let sz = arg_as_f64(args, nargs, 3).unwrap_or(0.28).clamp(0.1, 1.5) as f32;
                let r = arg_as_f64(args, nargs, 4).unwrap_or(0.32) as f32;
                let g = arg_as_f64(args, nargs, 5).unwrap_or(0.88) as f32;
                let b = arg_as_f64(args, nargs, 6).unwrap_or(0.98) as f32;
                let id = st.sim.spawn_cube(x, y, z, sz, [r, g, b]);
                st.needs_once = true;
                need_redraw = true;
                emit_stats_pkt = Some(make_stats_packet(&mut st));
                (*out).kind = EGFX_VAL_INT;
                (*out).as_val = EgfxValUnion { i: id };
                true
            }
            "spawn-crystal" => {
                let x = arg_as_f64(args, nargs, 0).unwrap_or(0.0) as f32;
                let y = arg_as_f64(args, nargs, 1).unwrap_or(0.74) as f32;
                let z = arg_as_f64(args, nargs, 2).unwrap_or(0.0) as f32;
                let id = st.sim.spawn_crystal(x, y, z);
                st.needs_once = true;
                need_redraw = true;
                emit_stats_pkt = Some(make_stats_packet(&mut st));
                (*out).kind = EGFX_VAL_INT;
                (*out).as_val = EgfxValUnion { i: id };
                true
            }
            "spawn-hazard" => {
                let x = arg_as_f64(args, nargs, 0).unwrap_or(0.0) as f32;
                let z = arg_as_f64(args, nargs, 1).unwrap_or(-1.2) as f32;
                let speed = arg_as_f64(args, nargs, 2).unwrap_or(1.5) as f32;
                let id = st.sim.spawn_hazard(x, z, speed);
                st.needs_once = true;
                need_redraw = true;
                emit_stats_pkt = Some(make_stats_packet(&mut st));
                (*out).kind = EGFX_VAL_INT;
                (*out).as_val = EgfxValUnion { i: id };
                true
            }
            "inspect" | "inspect-world" => {
                let lines = st.sim.inspect_text();
                write_owned_string(&mut *out, &lines);
                true
            }
            "reset" | "reset-world" => {
                let stage = arg_as_f64(args, nargs, 0).map(|v| (v as u32).max(1));
                st.sim.reset_game(stage);
                ctx.paused_flag.store(false, Ordering::Relaxed);
                st.last_time = host_now_sec(ctx.host);
                st.needs_once = true;
                need_redraw = true;
                emit_stats_pkt = Some(make_stats_packet(&mut st));
                (*out).kind = EGFX_VAL_BOOL;
                (*out).as_val = EgfxValUnion { b: true };
                true
            }
            "set-paused" => {
                let next = arg_as_bool(args, nargs, 0).unwrap_or(!st.sim.is_paused());
                let actual = st.sim.set_paused(next);
                ctx.paused_flag.store(actual, Ordering::Relaxed);
                st.last_time = host_now_sec(ctx.host);
                st.needs_once = true;
                need_redraw = true;
                emit_stats_pkt = Some(make_stats_packet(&mut st));
                (*out).kind = EGFX_VAL_BOOL;
                (*out).as_val = EgfxValUnion { b: actual };
                true
            }
            "reset-camera" => {
                st.sim.cam_yaw = DEFAULT_CAM_YAW;
                st.sim.cam_pitch = DEFAULT_CAM_PITCH;
                st.sim.cam_zoom = DEFAULT_CAM_ZOOM;
                st.needs_once = true;
                need_redraw = true;
                (*out).kind = EGFX_VAL_BOOL;
                (*out).as_val = EgfxValUnion { b: true };
                true
            }
            "stats" => {
                let adapter = st.gpu.adapter_info.name.clone();
                let fps = st.measured_fps;
                let frames = st.frames;
                let w = st.config.width;
                let h = st.config.height;
                let text = st.sim.stats_text(&adapter, fps, frames, w, h);
                write_owned_string(&mut *out, &text);
                true
            }
            _ => {
                write_err(err_buf, err_cap, &format!("Unknown egfx-bevy method: {m}"));
                false
            }
        }
    };

    if let Some(pkt) = emit_stats_pkt {
        host_emit_stats(ctx.host, ctx.surf, &pkt);
    }
    if need_redraw {
        host_request_redraw(ctx.host, ctx.surf);
    }
    ok
}

unsafe extern "C" fn bevy_destroy(user: *mut c_void) {
    if !user.is_null() {
        let _ = Box::from_raw(user as *mut BevyCtx);
    }
}

static BEVY_VTABLE: EgfxProviderVtable = EgfxProviderVtable {
    abi_version: EGFX_ABI_VERSION,
    name: b"egfx-bevy\0".as_ptr() as *const c_char,
    create: Some(bevy_create),
    resize: Some(bevy_resize),
    render: Some(bevy_render),
    grab_rgba: Some(bevy_grab_rgba),
    on_input: Some(bevy_on_input),
    destroy: Some(bevy_destroy),
    needs_redraw: Some(bevy_needs_redraw),
    call: Some(bevy_call),
};

#[no_mangle]
pub extern "C" fn egfx_bevy_native_version() -> i32 {
    EGFX_BEVY_NATIVE_VERSION
}

#[no_mangle]
pub extern "C" fn egfx_bevy_native_available() -> bool {
    get_shared_gpu().is_some()
}

#[no_mangle]
pub unsafe extern "C" fn egfx_bevy_register_egfx(host: *const EgfxHostApi) -> bool {
    if host.is_null() || (*host).abi_version != EGFX_ABI_VERSION {
        return false;
    }
    if let Some(reg) = (*host).register_provider {
        reg(&BEVY_VTABLE)
    } else {
        false
    }
}

// ---------------------------------------------------------------------------
// Headless Rust ECS Unit Tests (zero GPU required)
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn player_pos(sim: &mut PrismOrbitSim) -> Vec3 {
        let mut q = sim.world.query_filtered::<&Transform3d, With<Player>>();
        q.single(&sim.world).pos
    }

    fn set_player_pos(sim: &mut PrismOrbitSim, pos: Vec3) {
        let mut q = sim.world.query_filtered::<&mut Transform3d, With<Player>>();
        q.single_mut(&mut sim.world).pos = pos;
    }

    fn first_crystal_pos(sim: &mut PrismOrbitSim) -> Option<Vec3> {
        let mut q = sim.world.query_filtered::<&Transform3d, With<Crystal>>();
        q.iter(&sim.world).next().map(|tr| tr.pos)
    }

    fn first_hazard_pos(sim: &mut PrismOrbitSim) -> Option<Vec3> {
        let mut q = sim.world.query_filtered::<&Transform3d, With<Hazard>>();
        q.iter(&sim.world).next().map(|tr| tr.pos)
    }

    #[test]
    fn stage_initialization_spawns_all_roles_and_valid_mesh() {
        let mut sim = PrismOrbitSim::new();
        assert_eq!(sim.session().stage, 1);
        assert_eq!(sim.session().score, 0);
        assert_eq!(sim.session().hearts, MAX_HEARTS);
        assert_eq!(sim.session().state, GameState::Playing);
        assert!(sim.count_crystals() >= 7);

        let platforms = sim
            .world
            .query_filtered::<Entity, With<Platform>>()
            .iter(&sim.world)
            .count();
        let players = sim
            .world
            .query_filtered::<Entity, With<Player>>()
            .iter(&sim.world)
            .count();
        let hazards = sim
            .world
            .query_filtered::<Entity, With<Hazard>>()
            .iter(&sim.world)
            .count();
        assert_eq!(platforms, 5);
        assert_eq!(players, 1);
        assert!(hazards >= 1);

        let mut verts = Vec::new();
        let mut indices = Vec::new();
        sim.build_mesh(&mut verts, &mut indices);
        assert!(!verts.is_empty());
        assert_eq!(indices.len() % 3, 0);
        assert!(indices.iter().all(|&i| (i as usize) < verts.len()));

        // Verify every crystal octahedron triangle has finite outward unit normals.
        for v in &verts {
            let nlen = Vec3::from_array(v.normal).length();
            assert!((nlen - 1.0).abs() < 1e-3, "non-unit normal: {nlen}");
        }
    }

    #[test]
    fn player_movement_clamping_and_jump_gravity() {
        let mut sim = PrismOrbitSim::new();
        sim.cam_yaw = 0.0; // +X is right, -Z is forward.
        let start = player_pos(&mut sim);

        // Hold Right (Arrow Right) and step 30 frames (0.5s).
        sim.handle_key(EGFX_KEY_RIGHT, true, false);
        for _ in 0..30 {
            sim.step(1.0 / 60.0);
        }
        let moved = player_pos(&mut sim);
        assert!(moved.x > start.x + 1.0, "expected rightward motion, got {moved:?}");

        // Hold Right long enough to hit right arena boundary and verify clamping.
        for _ in 0..180 {
            sim.step(1.0 / 60.0);
        }
        let clamped = player_pos(&mut sim);
        assert!(
            clamped.x <= ARENA_PLAY_HALF + 1e-4 && clamped.x >= ARENA_PLAY_HALF - 0.05,
            "expected right boundary clamp, got {clamped:?}"
        );
        sim.handle_key(EGFX_KEY_RIGHT, false, false);

        // Press Space to jump and verify vertical arc rises then lands cleanly.
        let before_y = player_pos(&mut sim).y;
        sim.handle_key(EGFX_KEY_SPACE, true, false);
        let mut peak_y = before_y;
        for _ in 0..60 {
            sim.step(1.0 / 60.0);
            peak_y = peak_y.max(player_pos(&mut sim).y);
        }
        sim.handle_key(EGFX_KEY_SPACE, false, false);
        assert!(peak_y > before_y + 1.0, "expected jump arc peak > {}, got {peak_y}", before_y + 1.0);
        let landed_y = player_pos(&mut sim).y;
        assert!(
            (landed_y - (FLOOR_Y + PLAYER_HALF_Y)).abs() < 1e-3,
            "expected landing at floor, got {landed_y}"
        );
    }

    #[test]
    fn crystal_collection_increments_score_combo_and_spawns_particles() {
        let mut sim = PrismOrbitSim::new();
        let before_crystals = sim.count_crystals();
        let target = first_crystal_pos(&mut sim).expect("stage 1 has crystals");

        set_player_pos(&mut sim, Vec3::new(target.x, FLOOR_Y + PLAYER_HALF_Y, target.z));
        sim.step(1.0 / 60.0);

        assert_eq!(sim.count_crystals(), before_crystals - 1);
        assert_eq!(sim.session().score, 100);
        assert_eq!(sim.session().combo, 1);

        let events = sim.drain_events();
        assert!(events.iter().any(|e| matches!(
            e,
            GameEvent::CrystalCollected {
                score: 100,
                combo: 1,
                ..
            }
        )));

        let particles = sim
            .world
            .query_filtered::<Entity, With<Particle3d>>()
            .iter(&sim.world)
            .count();
        assert!(particles >= 8, "expected radial 3D particle burst");

        // Second rapid pickup should trigger 2x combo (+200 => 300).
        let target2 = first_crystal_pos(&mut sim).expect("more crystals remain");
        set_player_pos(&mut sim, Vec3::new(target2.x, FLOOR_Y + PLAYER_HALF_Y, target2.z));
        sim.step(1.0 / 60.0);
        assert_eq!(sim.session().combo, 2);
        assert_eq!(sim.session().score, 300);
    }

    #[test]
    fn collecting_final_crystal_advances_to_stage_2_and_respawns_board() {
        let mut sim = PrismOrbitSim::new();
        // Damage player once first so we can verify +1 heart recovery on stage clear.
        sim.world.resource_mut::<GameSession>().hearts = 2;

        let mut guard = 0;
        while let Some(pos) = first_crystal_pos(&mut sim) {
            set_player_pos(&mut sim, Vec3::new(pos.x, FLOOR_Y + PLAYER_HALF_Y, pos.z));
            sim.step(1.0 / 60.0);
            guard += 1;
            if sim.session().stage == 2 || guard > 30 {
                break;
            }
        }

        assert_eq!(sim.session().stage, 2);
        assert_eq!(sim.session().hearts, 3, "stage clear should restore +1 heart up to 3");
        assert!(sim.count_crystals() >= 8, "stage 2 should spawn fresh crystals");
        let events = sim.drain_events();
        assert!(events
            .iter()
            .any(|e| matches!(e, GameEvent::StageClear { stage: 2, .. })));
    }

    #[test]
    fn hazard_collision_decrements_hearts_with_invuln_and_triggers_gameover() {
        let mut sim = PrismOrbitSim::new();
        assert_eq!(sim.session().hearts, 3);

        // Hit 1: move player onto hazard.
        let hpos = first_hazard_pos(&mut sim).expect("stage 1 has hazard");
        set_player_pos(&mut sim, Vec3::new(hpos.x, FLOOR_Y + PLAYER_HALF_Y, hpos.z));
        sim.step(1.0 / 60.0);
        assert_eq!(sim.session().hearts, 2);
        assert_eq!(sim.session().state, GameState::Playing);

        // Immediate overlap during invulnerability must NOT deduct another heart.
        let hpos_next = first_hazard_pos(&mut sim).unwrap();
        set_player_pos(&mut sim, Vec3::new(hpos_next.x, FLOOR_Y + PLAYER_HALF_Y, hpos_next.z));
        sim.step(1.0 / 60.0);
        assert_eq!(sim.session().hearts, 2, "invulnerability window must prevent double hit");

        // Advance past invulnerability (1.7s) and take 2 more hits to reach GameOver.
        for hit_expected in [1u32, 0u32] {
            for _ in 0..110 {
                // Keep player far away while ticking down invulnerability.
                set_player_pos(&mut sim, Vec3::new(4.0, FLOOR_Y + PLAYER_HALF_Y, 4.0));
                sim.step(1.0 / 60.0);
            }
            let hp = first_hazard_pos(&mut sim).unwrap();
            set_player_pos(&mut sim, Vec3::new(hp.x, FLOOR_Y + PLAYER_HALF_Y, hp.z));
            sim.step(1.0 / 60.0);
            assert_eq!(sim.session().hearts, hit_expected);
        }

        assert_eq!(sim.session().state, GameState::GameOver);
        let events = sim.drain_events();
        assert!(events.iter().any(|e| matches!(
            e,
            GameEvent::PlayerHurt {
                hearts: 0,
                gameover: true,
                ..
            }
        )));

        // Pressing Space during GameOver cleanly restarts Stage 1.
        sim.handle_key(EGFX_KEY_SPACE, true, false);
        assert_eq!(sim.session().state, GameState::Playing);
        assert_eq!(sim.session().hearts, MAX_HEARTS);
        assert_eq!(sim.session().score, 0);
        assert_eq!(sim.session().stage, 1);
    }

    #[test]
    fn reset_restores_stage_one_hearts_and_zero_score() {
        let mut sim = PrismOrbitSim::new();
        {
            let mut s = sim.world.resource_mut::<GameSession>();
            s.stage = 4;
            s.score = 1850;
            s.hearts = 1;
            s.state = GameState::GameOver;
        }
        sim.reset_game(None);
        assert_eq!(sim.session().stage, 1);
        assert_eq!(sim.session().score, 0);
        assert_eq!(sim.session().hearts, MAX_HEARTS);
        assert_eq!(sim.session().state, GameState::Playing);
        assert!(sim.count_crystals() >= 7);
    }

    #[test]
    fn live_editor_spawns_are_visible_in_inspect_and_stats() {
        let mut sim = PrismOrbitSim::new();
        let initial_crystals = sim.count_crystals();

        let cid = sim.spawn_crystal(1.5, 0.85, -1.2);
        let hid = sim.spawn_hazard(-1.2, 0.5, 1.8);
        let bid = sim.spawn_cube(0.5, 2.5, 0.5, 0.3, [0.4, 0.9, 1.0]);
        assert!(cid >= 0 && hid >= 0 && bid >= 0);
        assert_eq!(sim.count_crystals(), initial_crystals + 1);

        let inspect = sim.inspect_text();
        assert!(inspect.contains("Stage 1"));
        assert!(inspect.contains("State: playing"));
        assert!(inspect.contains("[Player  ]"));
        assert!(inspect.contains("[Platform]"));
        assert!(inspect.contains("live_crystal_1"));
        assert!(inspect.contains("live_sentinel_2"));
        assert!(inspect.contains("cube_3"));

        let stats = sim.stats_text("MockGPU", 60.0, 10, 800, 600);
        assert!(stats.contains("stage=1\n"));
        assert!(stats.contains("score=0\n"));
        assert!(stats.contains("hearts=3\n"));
        assert!(stats.contains(&format!("crystals={}\n", initial_crystals + 1)));
        assert!(stats.contains("state=playing\n"));
        assert!(stats.contains("fps=60.0\n"));
    }

    #[test]
    fn gamepad_camera_relative_movement_and_pause_restart_keys() {
        let mut sim = PrismOrbitSim::new();
        // Rotate camera 90 degrees so screen-right corresponds to -Z.
        sim.cam_yaw = FRAC_PI_2;
        let start = player_pos(&mut sim);

        sim.handle_gamepad_axis(EGFX_GP_AXIS_LEFT_X, 1.0);
        for _ in 0..24 {
            sim.step(1.0 / 60.0);
        }
        let moved = player_pos(&mut sim);
        assert!(
            moved.z < start.z - 0.5,
            "expected camera-relative screen-right (-Z) motion at yaw=PI/2, got {moved:?}"
        );
        sim.handle_gamepad_axis(EGFX_GP_AXIS_LEFT_X, 0.0);

        // Press P to pause: stepping must freeze elapsed clock & player position.
        sim.handle_key(EGFX_KEY_P, true, false);
        assert!(sim.is_paused());
        let frozen_pos = player_pos(&mut sim);
        sim.handle_gamepad_button(EGFX_GP_BTN_SOUTH, true);
        for _ in 0..20 {
            sim.step(1.0 / 60.0);
        }
        assert_eq!(player_pos(&mut sim), frozen_pos);

        // Press P again to resume, then R to restart cleanly.
        sim.handle_key(EGFX_KEY_P, true, false);
        assert!(!sim.is_paused());
        sim.world.resource_mut::<GameSession>().score = 900;
        sim.handle_key(EGFX_KEY_R, true, false);
        assert_eq!(sim.session().score, 0);
        assert_eq!(sim.session().stage, 1);

        // Right stick orbits 3D camera, R1 zooms in, North resets camera defaults.
        let yaw0 = sim.cam_yaw;
        let zoom0 = sim.cam_zoom;
        sim.handle_gamepad_axis(EGFX_GP_AXIS_RIGHT_X, 0.9);
        sim.handle_gamepad_button(EGFX_GP_BTN_R1, true);
        for _ in 0..15 {
            sim.step(1.0 / 60.0);
        }
        assert!(sim.cam_yaw > yaw0 + 0.2, "right stick should orbit yaw");
        assert!(sim.cam_zoom < zoom0 - 0.1, "R1 should zoom camera in");
        sim.handle_gamepad_axis(EGFX_GP_AXIS_RIGHT_X, 0.0);
        sim.handle_gamepad_button(EGFX_GP_BTN_R1, false);
        sim.handle_gamepad_button(EGFX_GP_BTN_NORTH, true);
        assert!((sim.cam_yaw - DEFAULT_CAM_YAW).abs() < 1e-4);
        assert!((sim.cam_zoom - DEFAULT_CAM_ZOOM).abs() < 1e-4);
    }

    #[test]
    fn all_six_stage_blueprints_spawn_safely_away_from_player() {
        for stage in 1..=7 {
            let (crystals, hazards) = build_stage_blueprint(stage);
            assert!(crystals.len() >= 7, "stage {stage} should have >= 7 crystals");
            assert!(!hazards.is_empty(), "stage {stage} should have >= 1 hazard");
            if stage >= 6 {
                assert!(hazards.len() >= 3, "endless stage {stage} should add bonus sentinel");
            }
            for pat in &hazards {
                let p0 = eval_patrol_pos(pat, 0.0);
                let dist = Vec3::new(p0.x - PLAYER_SPAWN.x, 0.0, p0.z - PLAYER_SPAWN.z).length();
                assert!(
                    dist >= 1.8,
                    "stage {stage} hazard spawns too close to player at t=0: dist={dist:.2}, pos={p0:?}"
                );
            }
        }
    }
}
