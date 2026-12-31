//
//  TVPlanGate.swift
//  EnterSpaceTV
//
//  The Theater, Music and Photos screens are shared with iPhone, iPad and Mac,
//  where they show a plan screen without a plan. Apple TV has its own free
//  home, which has no way into them.
//

import SwiftUI

extension View {
    func requiresPlan(_ feature: PlanFeature) -> some View { self }
}
