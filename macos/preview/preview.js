import * as THREE from "three";
import {GLTFLoader} from "three/addons/loaders/GLTFLoader.js";
import {createFighter, dispose} from "./fighter.js";

const $=selector=>document.querySelector(selector);
const stage=$("#stage"), status=$("output");
const send=(action,extras={})=>window.webkit.messageHandlers.characters.postMessage({action,...extras});
const v=(x=0,y=0,z=0)=>new THREE.Vector3(x,y,z);
const clamp=THREE.MathUtils.clamp;
const chinese={"Sun Wukong":"孙悟空","Zhu Bajie":"猪八戒","Sha Seng":"沙僧","Tang Seng":"唐僧","Bull Demon King":"牛魔王","Princess Iron Fan":"铁扇公主"};
function nameOf(file){return file.replace(/\.glb$/i,"").replace(/[ _-]+rigged$/i,"").replace(/[ _)\-]+/g," ").trim().replace(/^Tang Jeng$/i,"Tang Seng");}

const scene=new THREE.Scene();

scene.fog=new THREE.FogExp2(0xcfc9ab,.012);
const camera=new THREE.PerspectiveCamera(42,1,.05,180);
let renderer;
try { renderer=new THREE.WebGLRenderer({canvas:$("canvas"),antialias:true,alpha:true}); }
catch { status.textContent="The character preview requires WebGL 2."; }
scene.add(new THREE.HemisphereLight(0xfff6ec,0xadbcc9,2.2));
const key=new THREE.DirectionalLight(0xffdfae,2.7); key.position.set(3,6,5);scene.add(key);
const rim=new THREE.DirectionalLight(0x95deff,1.4);rim.position.set(-4,4,-3);scene.add(rim);
const terrainMesh=new THREE.PlaneGeometry(120,120,24,24);
const points=terrainMesh.attributes.position;
for (let i=0;i<points.count;i++) {
    const rim=Math.max(0,Math.abs(points.getX(i))-16,Math.abs(points.getY(i))-16);
    points.setZ(i,-.018*rim*rim);
}
terrainMesh.computeVertexNormals();
const ground=new THREE.Mesh(terrainMesh,new THREE.MeshStandardMaterial({color:0xc4b88d}));
ground.rotation.x=-Math.PI/2;
ground.position.y=-.035;
scene.add(ground);
function terrain(url) {
    new THREE.TextureLoader().load(url, texture=>{
        texture.colorSpace=THREE.SRGBColorSpace;
        texture.anisotropy=Math.min(8,renderer.capabilities.getMaxAnisotropy());
        ground.material.map=texture;
        ground.material.color.set(0xffffff);
        ground.material.needsUpdate=true;
    });
}

const fighters=[createFighter(scene,-1),createFighter(scene,1)];
const menus=[...document.querySelectorAll("select")];
const healthBars=[...document.querySelectorAll("meter")];
const vitals=[...document.querySelectorAll(".vitals")];
const chosen=["",""], generations=[0,0], messages=["",""];
const pads=[0,0,0,0], keys=new Set(), cameraTarget=v();
let selected=0, orbit=.66, pitch=.21, manualRun=false, versus=false, last=0;
const idleControls={x:0,y:0,run:false};
let expanded=false;

function updateBout() {
    const enabled=expanded && fighters.every(f=>f.connected && f.ready);
    if (enabled!==versus) {
        versus=enabled;
        fighters.forEach(f=>f.reset());
    }
    $("#hud").hidden=!versus;
}

function showStatus() {
    status.textContent=messages.filter((message,i)=>fighters[i].connected && message).join(" · ");
}

function choose(slot) {
    const name=menus[slot].value;
    chosen[slot]=name;
    generations[slot]++;
    messages[slot]=name ? "Loading P"+(slot+1)+"…" : "Add a GLB to the Characters folder.";
    showStatus();
    if (name) send("load",{slot:String(slot),name});
}

function catalog(names,choices) {
    const sorted=[...names].sort((a,b)=>Number(nameOf(b)==="Sun Wukong")-Number(nameOf(a)==="Sun Wukong") || a.localeCompare(b));
    menus.forEach((menu,i)=>{
        if (sorted.length && sorted.length===menu.options.length && sorted.every((file,j)=>menu.options[j].value===file)) return;
        menu.replaceChildren(...sorted.map(file=>{
            const name=nameOf(file);
            return new Option(chinese[name] ? name+" ("+chinese[name]+")" : name,file);
        }));
        if (sorted.includes(chosen[i])) { menu.value=chosen[i]; return; }
        if (sorted.includes(choices[i])) menu.value=choices[i];
        else if (i===1 && sorted.length>1) menu.selectedIndex=1;
        choose(i);
    });
}

async function loaded(slot,name,bytes) {
    if (name!==chosen[slot] || !renderer) return;
    const generation=generations[slot];
    let root;
    try {
        if (!bytes) throw new Error("File could not be read.");
        const data=Uint8Array.from(atob(bytes),c=>c.charCodeAt(0));
        root=(await new GLTFLoader().parseAsync(data.buffer,"")).scene;
        if (generation!==generations[slot]) { dispose(root); return; }
        fighters[slot].equip(root,nameOf(name));
        messages[slot]="";
        updateBout();
    } catch (error) {
        if (root) dispose(root);
        if (generation===generations[slot]) messages[slot]="Cannot display "+nameOf(name)+". "+error.message;
    }
    showStatus();
}

function update(reports,selectedSlot,arenaExpanded) {
    expanded=arenaExpanded;
    $("#fullscreen").textContent=expanded ? "Exit fullscreen" : "Fullscreen";
    selected=selectedSlot;
    reports.forEach(([connected,...input],i)=>{
        const fighter=fighters[i], other=fighters[1-i];
        if (connected!==fighter.connected) {
            fighter.connected=connected;
            if (connected && other.connected) fighter.join(other,orbit);
            showStatus();
        }
        if (connected) fighter.input(...input);
    });
    updateBout();
}

function separatePlayers() {
    const [a,b]=fighters.map(f=>f.position);
    const offset=b.clone().sub(a);
    const distance=offset.length();
    if (distance>=1.1) return;
    if (distance===0) offset.set(1,0,0); else offset.divideScalar(distance);
    const correction=(1.1-distance)/2;
    a.addScaledVector(offset,-correction).clampScalar(-14,14);
    b.addScaledVector(offset,correction).clampScalar(-14,14);
}

function resolveCombat() {
    const hits=fighters.map((f,i)=>f.damageAgainst(fighters[1-i]));
    hits.forEach((damage,i)=>{
        if (damage) {
            fighters[i].markHit();
            fighters[1-i].takeHit(damage);
        }
    });
    fighters.forEach((f,i)=>{
        const text=f.health ? f.health+" HP"+(f.protected ? " · Protected" : "") : "KO · Respawn in "+f.respawn+"s";
        if (vitals[i].textContent!==text) vitals[i].textContent=text;
        if (healthBars[i].value!==f.health) healthBars[i].value=f.health;
    });
}

function draw(dt) {
    const w=stage.clientWidth,h=stage.clientHeight;
    if (!w || !h) return;
    if ($("canvas").width!==Math.floor(w*renderer.getPixelRatio()) || $("canvas").height!==Math.floor(h*renderer.getPixelRatio())) {
        renderer.setSize(w,h,false);camera.aspect=w/h;camera.updateProjectionMatrix();
    }
    const present=fighters.filter(f=>f.connected);
    if (!present.length) return;
    const controlled=fighters[selected];
    const [rx,ry]=controlled.connected ? controlled.look : [0,0];
    const lookX=rx+pads[2], lookY=ry+pads[3];
    if (Math.abs(lookX)>.12) orbit+=lookX*2.27*dt;
    if (Math.abs(lookY)>.12) pitch=clamp(pitch+lookY*1.31*dt,-.035,.96);
    const controls={
        x:pads[0]+Number(keys.has("KeyD"))-Number(keys.has("KeyA")),
        y:pads[1]+Number(keys.has("KeyW"))-Number(keys.has("KeyS")),
        run:manualRun || keys.has("ShiftLeft") || keys.has("ShiftRight")
    };
    fighters.forEach((f,i)=>{
        if (f.connected) f.step(dt,orbit,versus ? fighters[1-i] : null,f===controlled ? controls : idleControls);
    });
    if (present.length===2) separatePlayers();
    if (versus) resolveCombat();
    const target=present[0].position.clone().lerp(present[present.length-1].position,.5);
    target.y=1.3+.4*Math.max(...present.map(f=>f.lift));
    cameraTarget.lerp(target,last ? 1-Math.exp(-dt*12) : 1);
    const separation=present[0].position.distanceTo(present[present.length-1].position);
    const radius=(10.8+separation*.55/Math.tan(camera.fov*Math.PI/360))*Math.max(1,1/camera.aspect);
    camera.position.copy(cameraTarget).add(v(Math.sin(orbit)*Math.cos(pitch),Math.sin(pitch),Math.cos(orbit)*Math.cos(pitch)).multiplyScalar(radius));
    camera.lookAt(cameraTarget);
    stage.style.backgroundPosition=(50-orbit*48)+"% "+(50+pitch*40)+"%";
    renderer.render(scene,camera);
}

const keyActions={KeyJ:"jump",KeyK:"fight",KeyI:"slam",KeyL:"dodge",KeyU:"spin"};
function fullscreen(){ send("fullscreen"); }
window.addEventListener("keydown",e=>{
    if(e.target.tagName==="SELECT" || e.metaKey || e.ctrlKey || e.altKey)return;
    if (e.code==="Escape" && expanded) {
        e.preventDefault();
        if (!e.repeat) fullscreen();
        return;
    }
    keys.add(e.code);
    if(keyActions[e.code] || e.code==="F11"){
        e.preventDefault();
        if(!e.repeat){if(e.code==="F11")fullscreen();else fighters[selected].start(keyActions[e.code]);}
    }
});
window.addEventListener("keyup",e=>keys.delete(e.code));
window.addEventListener("blur",()=>{keys.clear();pads.fill(0);});
function stick(el,index){
    const knob=el.querySelector("i");
    const update=e=>{
        const r=el.getBoundingClientRect(),x=(e.clientX-r.left-r.width/2)/18,y=(r.top+r.height/2-e.clientY)/18;
        const mag=Math.max(1,Math.hypot(x,y));pads[index]=x/mag;pads[index+1]=y/mag;
        knob.style.transform="translate("+12*x/mag+"px,"+(-12*y/mag)+"px)";
    };
    el.onpointerdown=e=>{el.setPointerCapture(e.pointerId);stage.focus();update(e);};
    el.onpointermove=e=>{if(el.hasPointerCapture(e.pointerId))update(e);};
    el.onlostpointercapture=()=>{pads[index]=pads[index+1]=0;knob.style.transform="";};
}
stick($("#move"),0);stick($("#look"),2);
$("#fullscreen").onclick=fullscreen;
$("#reset").onclick=()=>{orbit=.66;pitch=.21;};
$("#run").onclick=()=>{manualRun=!manualRun;$("#run").setAttribute("aria-pressed",manualRun);};
for(const button of document.querySelectorAll("[data-action]"))button.onclick=()=>fighters[selected].start(button.dataset.action);
menus.forEach((menu,i)=>{
    menu.onpointerdown=menu.onfocus=()=>send("list");
    menu.onchange=()=>choose(i);
});
window.preview={update,catalog,loaded,terrain};
if(renderer){
    renderer.setPixelRatio(Math.min(window.devicePixelRatio,2));
    renderer.setAnimationLoop(now=>{draw(last?Math.min(.08,(now-last)/1000):0);last=now;});
    send("ready");
}
