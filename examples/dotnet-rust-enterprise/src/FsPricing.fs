module FsPricing

open System

let fsharpTag () : string =
    "F#/" + Environment.Version.Major.ToString()

let tierDiscountPct (tier: string) (qty: int) : int =
    match tier.ToLowerInvariant() with
    | "enterprise" when qty >= 10 -> 20
    | "enterprise" -> 12
    | "vip" when qty >= 5 -> 10
    | "vip" -> 5
    | _ when qty >= 20 -> 5
    | _ -> 0

let weightedScore (xs: float[]) : float =
    if xs.Length = 0 then 0.0
    else
        let mutable sum = 0.0
        for i = 0 to xs.Length - 1 do
            sum <- sum + xs.[i] * float (i + 1)
        sum / float xs.Length
