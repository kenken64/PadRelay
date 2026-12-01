import * as THREE from "three";
import {CharacterRig, ease} from "./rig.js";

const v = (x=0,y=0,z=0) => new THREE.Vector3(x,y,z);
const clamp = THREE.MathUtils.clamp;

export function dispose(root){
    const meshes=new Set(),materials=new Set(),textures=new Set(),skeletons=new Set();
    root.traverse(n=>{
        if(n.geometry) meshes.add(n.geometry);
        if(n.skeleton)skeletons.add(n.skeleton);
        for(const m of [].concat(n.material||[])){materials.add(m);for(const value of Object.values(m))if(value?.isTexture)textures.add(value);}
    });
    for(const set of [meshes,materials,textures,skeletons]) for(const item of set)item.dispose();
}

export function createFighter(scene, side) {
    const actor=new THREE.Group(), pivot=new THREE.Group();actor.add(pivot);scene.add(actor);actor.visible=false;
    const ring=new THREE.Mesh(new THREE.RingGeometry(.87,1,64),new THREE.MeshBasicMaterial({color:0xffbb60,transparent:true,side:THREE.DoubleSide,depthWrite:false}));
    ring.rotation.x=-Math.PI/2; scene.add(ring); ring.visible=false;
    const trailPoints=[];
    const trailGeo=new THREE.BufferGeometry();
    const vertices=new Float32Array(10*6);
    trailGeo.setAttribute("position",new THREE.BufferAttribute(vertices,3));
    const indices=[];
    for(let i=0;i<9;i++){const a=i*2;indices.push(a,a+1,a+2,a+2,a+1,a+3);}
    trailGeo.setIndex(indices);
    const trail=new THREE.Mesh(trailGeo,new THREE.MeshBasicMaterial({color:0xffda86,transparent:true,opacity:.56,side:THREE.DoubleSide,depthWrite:false}));
    trail.frustumCulled=false;trail.visible=false;scene.add(trail);

    let rig, health=100, respawn=0, protection=0, hit=false, lastTip;
    let axes=[0,0,0,0],flags=0,triggerHeld=false;

    let orbit=.66,yaw=0,phase=0,stride=0,jump=.78,dodge=.36;
    const dodgeDir=v(), motion=v();
    let action="",time=0,duration=1,queued=false,impactAge=1,contact=false;
    const durations={fight:.74,combo:.66,aerial:.74,spin:.98,slam:1.08};
    function start(kind){
        if(!rig || !actor.visible || !health)return;
        if(kind==="jump"){
            if(jump>=.78 && dodge>=.36 && action!=="spin" && action!=="slam") jump=0;
            return;
        }
        if(kind==="dodge"){
            if(jump<.78 || dodge<.36 || action)return;
            moveDirection(dodgeDir);
            if(!dodgeDir.lengthSq()) dodgeDir.set(-Math.sin(yaw),0,-Math.cos(yaw));
            dodge=0;return;
        }
        if(dodge<.36)return;
        if(action){
            if(kind==="fight" && ["fight","combo","aerial"].includes(action) && time>.22*duration) queued=true;
            return;
        }
        if(kind==="spin" && jump<.78)return;
        action=kind==="fight" && jump<.78?"aerial":kind;
        hit=false;lastTip=null;duration=durations[action];time=0;queued=false;contact=false;
        if(kind==="slam") duration=Math.max(duration,(.78-jump)/.47);
    }

    function input(lx,ly,rx,ry,mask,rt){
        axes=[lx,ly,rx,ry].map(n=>clamp(n/32767,-1,1));
        for(const [bit,kind] of [[4096,"jump"],[8192,"dodge"],[16384,"fight"],[32768,"slam"]])
            if((mask&bit) && !(flags&bit))start(kind);
        if(rt>=140 && !triggerHeld){start("spin");triggerHeld=true;}
        if(rt<100)triggerHeld=false;
        flags=mask;
    }

    let manual={x:0,y:0,run:false};

    function equip(root, name) {
        const next = new CharacterRig(root,name);
        if (rig) { pivot.remove(rig.root); dispose(rig.root); }
        rig=next;
        root.scale.multiplyScalar(rig.displayScale);
        root.position.y-=rig.hipHeight*rig.displayScale;
        pivot.add(root);
        lastTip=null;
    }

    function reset() {
        health=100; respawn=0; protection=0; action=""; time=0; queued=false;
        jump=.78; dodge=.36; stride=0; impactAge=1; lastTip=null; hit=false;
        trailPoints.length=0; trail.visible=false; ring.visible=false;
        actor.rotation.z=0; pivot.rotation.x=0;
    }

    function join(other, angle) {
        actor.position.copy(other.position);
        actor.position.x+=side*1.6*Math.cos(angle);
        actor.position.z-=side*1.6*Math.sin(angle);
        actor.position.clampScalar(-14,14);
        yaw=angle-side*Math.PI/2;
    }

    function moveDirection(out){
        const x=clamp(axes[0]+manual.x,-1,1);
        const y=clamp(axes[1]+manual.y,-1,1);
        const mag=Math.hypot(x,y);
        out.set(Math.cos(orbit)*x-Math.sin(orbit)*y,0,-Math.sin(orbit)*x-Math.cos(orbit)*y);
        if(mag<=.12){out.set(0,0,0);return 0;}
        out.normalize();return clamp((mag-.12)/.88,0,1);
    }
    function updateTrail(t){
        if(action!=="spin" || t<.2 || t>.89){trailPoints.length=0;trail.visible=false;return;}
        const tip=rig.tip();
        trailPoints.push(tip);if(trailPoints.length>10)trailPoints.shift();
        trailPoints.forEach((point,i)=>{
            point.toArray(vertices,i*6);
            point.clone().lerp(actor.position,.09).toArray(vertices,i*6+3);
        });
        trailGeo.attributes.position.needsUpdate=true;
        trailGeo.setDrawRange(0,Math.max(0,trailPoints.length-1)*6);
        trail.visible=trailPoints.length>1;
    }

    function step(dt, angle, opponent, controls) {
        orbit=angle;
        manual=controls;
        if (!health) {
            respawn=Math.max(0,respawn-dt);
            actor.rotation.z=-Math.min(1,(3-respawn)*3)*Math.PI/2;
            if (respawn>0) return;
            reset(); join(opponent,orbit); protection=1;
        }
        protection=Math.max(0,protection-dt);
        const run=manual.run || !!(flags&512);
        time+=dt;jump=Math.min(.78,jump+dt);
        let speed=moveDirection(motion);
        if(action==="spin" || action==="slam")speed=0;
        if(dodge<.36){
            const before=dodge/.36;dodge=Math.min(.36,dodge+dt);
            actor.position.addScaledVector(dodgeDir,1.65*((1-before)**2-(1-dodge/.36)**2));speed=0;
        }
        if(speed){
            if(action)speed*=1-.8*Math.sin(Math.PI*clamp(time/duration,0,1));
            actor.position.addScaledVector(motion,dt*speed*(run?5.7:2.7));
        }
        if (opponent || speed) {
            const direction=opponent ? opponent.position.clone().sub(actor.position) : motion;
            const desired=Math.atan2(direction.x,direction.z);
            yaw+=Math.atan2(Math.sin(desired-yaw),Math.cos(desired-yaw))*Math.min(1,dt*14);
        }
        actor.position.clampScalar(-14,14);
        stride+=clamp(speed-stride,-dt*9,dt*9);phase+=dt*(run?12:8)*stride;
        const t=clamp(time/duration,0,1), air=jump/.78, lift=4*air*(1-air);
        actor.rotation.y=yaw+(action==="spin"?2*Math.PI*ease(.16,.84,t):0);
        pivot.position.y=(rig ? rig.hipHeight*rig.displayScale : 0)+lift*1.55+.07*Math.abs(Math.cos(phase))*stride;
        pivot.rotation.x=air===1?0:2*Math.PI*ease(.06,.92,air);
        if(rig){
            lastTip=rig.tip();
            rig.pose({phase,stride,run,tuck:lift,dodge:Math.sin(Math.PI*dodge/.36),kind:action,t});
            updateTrail(t);
            if(action==="slam" && t>=.47 && !contact){
                contact=true;impactAge=0;ring.position.copy(rig.tip());ring.position.y=.025;
            }
        }
        impactAge+=dt;
        ring.visible=impactAge<.55;
        if(ring.visible){const u=impactAge/.55;ring.scale.setScalar(.12+2.5*u*(2-u));ring.material.opacity=1-u*u;}
        if(action && t>=1){
            const previous=action;action="";
            if(queued)start(previous==="fight"?"combo":"fight");
        }
    }

    function damageAgainst(other) {
        if (!rig || hit || !health || !other.vulnerable) return 0;
        if (action==="slam" && ring.visible && other.lift<.8) {
            return ring.position.distanceTo(other.position)<=ring.scale.x+.55 ? 28 : 0;
        }
        const beat=time/duration;
        if (!action || action==="slam" || beat<.24 || beat>.78) return 0;
        const tip=rig.tip();
        const shaft=new THREE.Line3(rig.weapon.joint.getWorldPosition(v()),tip);
        const sweep=new THREE.Line3(lastTip ?? tip,tip);
        for (const height of [.75,1.5,2.25]) {
            const center=other.position.clone();
            center.y+=height+other.lift;
            if ([shaft,sweep].some(line=>line.closestPointToPoint(center,true,v()).distanceToSquared(center)<.55**2)) {
                return action==="spin" ? 22 : 16;
            }
        }
        return 0;
    }

    function takeHit(damage) {
        health=Math.max(0,health-damage);
        if (!health) {
            respawn=3; action=""; queued=false; ring.visible=false; trail.visible=false;
        }
    }

    return {
        equip, input, start, step, reset, join, damageAgainst, takeHit,
        position:actor.position,
        get connected(){ return actor.visible; },
        set connected(value){
            actor.visible=value;
            reset(); input(0,0,0,0,0,0);
            if (!value) actor.position.set(0,0,0);
        },
        get ready(){ return !!rig; },
        get look(){ return axes.slice(2); },
        get health(){ return health; },
        get respawn(){ return Math.ceil(respawn); },
        get protected(){ return protection>0; },
        get vulnerable(){ return !!health && !protection && !(dodge>.06 && dodge<.32); },
        get lift(){ const fraction=jump/.78; return 6.2*fraction*(1-fraction); },
        markHit(){ hit=true; }
    };
}
