import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import {Scene} from "three";
import {GLTFLoader} from "three/addons/loaders/GLTFLoader.js";
import {createFighter} from "./fighter.js";

const scene=new Scene();
const fighters=[createFighter(scene,-1), createFighter(scene,1)];
const data=await readFile(new URL("../../server/assets/Sun_Wukong_Rigged.glb",import.meta.url));
for (const fighter of fighters) {
    const glb=await new GLTFLoader().parseAsync(data.buffer.slice(data.byteOffset,data.byteOffset+data.byteLength),"");
    fighter.equip(glb.scene,"Sun Wukong");
    fighter.connected=true;
}
const [first,second]=fighters;
second.join(first,0);
function frames(count) {
    for (let i=0;i<count;i++) {
        fighters.forEach((f,slot)=>f.step(1/60,0,fighters[1-slot],{x:0,y:0,run:false}));
        const damage=first.damageAgainst(second);
        if (damage) { first.markHit(); second.takeHit(damage); }
    }
}
frames(60);
for (let i=1;i<=4;i++) {
    first.input(0,0,0,0,0x8000,0);
    first.input(0,0,0,0,0,0);
    frames(72);
    assert.equal(second.health,Math.max(0,100-28*i),"one shockwave hit per slam");
    assert.equal(first.health,100);
}
assert.ok(second.respawn>0);
frames(155);
assert.equal(second.health,100);
assert.equal(second.protected,true);
frames(60);
assert.equal(second.vulnerable,true);
second.input(0,0,0,0,0x2000,0);
frames(8);
assert.equal(second.vulnerable,false,"dodge avoids strikes");
second.connected=false;
assert.equal(first.connected,true);
assert.equal(second.connected,false);
console.log("Two-player combat, KO, respawn, protection and dodge passed.");
