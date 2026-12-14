#Requires -Modules ActiveDirectory, GroupPolicy
<#
.SYNOPSIS
    Création des GPO Agrisky et de leurs liens à partir de l'onglet « GPO » du registre des matricules.

.DESCRIPTION
    Entrée : Export-AD-GPO.csv (Fichier > Télécharger > CSV sur l'onglet « GPO »)
      Colonnes : Nom, Cible, OU, Ordre, Description
        - Nom         : C_<PORTEE>_<Fonction> (ordinateur) ou U_<PORTEE>_<Fonction> (utilisateur)
        - Cible       : Ordinateur, Utilisateur ou Domaine
        - OU          : chemin de l'OU de liaison (ex. Postes/ORL/Conception) ; vide = racine du domaine
        - Ordre       : ordre du lien sur l'OU (1 = prioritaire)
        - Description : reprise dans le commentaire de la GPO

    Pour chaque ligne :
      1. création de la GPO si elle n'existe pas, avec la description en commentaire ;
      2. désactivation de la partie inutile (paramètres utilisateur pour C_, ordinateur pour U_),
         ce qui accélère l'application et évite de paramétrer au mauvais endroit ;
      3. liaison à l'OU, puis ordre du lien.

    Les GPO sont créées vides : les paramètres se règlent ensuite dans la console de gestion des
    stratégies de groupe, chaque modification étant tracée par un ticket GLPI.

    Idempotent : une GPO ou un lien qui existe déjà est ignoré. Le script ne supprime, ne délie
    et ne modifie jamais le contenu d'une GPO existante. La Default Domain Policy est ignorée.

.EXAMPLE
    .\AGRISKY-CreateGPO.ps1 -WhatIf -Verbose     # simulation
    .\AGRISKY-CreateGPO.ps1 -Verbose              # création réelle
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$FichierGpo = (Join-Path $PSScriptRoot 'Export-AD-GPO.csv')
)

$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory
Import-Module GroupPolicy

#region --- Journalisation ---------------------------------------------------------------------
$LogFolder = Join-Path $PSScriptRoot 'Les Logs Scripts'
$LogFile   = Join-Path $LogFolder "LogsduScript-Agrisky-CreateGPO_$(Get-Date -Format 'yyyy-MM-dd').log"
if (-not (Test-Path $LogFolder)) { New-Item -Path $LogFolder -ItemType Directory -Force -WhatIf:$false | Out-Null }

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO','SUCCESS','ERROR','WARN')][string]$Level = 'INFO'
    )
    $Prefixe = if ($WhatIfPreference) { '[SIMULATION] ' } else { '' }
    Add-Content -Path $LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [$Level] $Prefixe$Message" -Encoding UTF8 -WhatIf:$false
    if ($Level -in 'ERROR', 'WARN') { Write-Warning $Message } else { Write-Verbose $Message }
}
#endregion

#region --- Préparation -------------------------------------------------------------------------
if (-not (Test-Path $FichierGpo)) { throw "Fichier introuvable : $FichierGpo" }
$Lignes = @(Import-Csv -Path $FichierGpo -Delimiter ',' -Encoding UTF8 |
            Where-Object { "$($_.Nom)".Trim() })

$DomainDN = (Get-ADDomain).DistinguishedName

# "Postes/ORL/Conception" -> "OU=Conception,OU=ORL,OU=Postes,DC=agrisky,DC=lan" ; vide -> racine du domaine
function ConvertTo-OuDN {
    param([string]$Chemin)
    $Chemin = "$Chemin".Trim().Trim('/')
    if (-not $Chemin) { return $DomainDN }
    $Parties = $Chemin.Split('/'); [array]::Reverse($Parties)
    (($Parties | ForEach-Object { "OU=$_" }) -join ',') + ",$DomainDN"
}

function Test-OuExiste {
    param([string]$DN)
    if ($DN -eq $DomainDN) { return $true }
    [bool](Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$DN'" -ErrorAction SilentlyContinue)
}

function Get-GpoParNom {
    param([string]$Nom)
    try { Get-GPO -Name $Nom } catch { $null }
}

# Ordre de traitement : par OU, puis par ordre de lien, pour que les liens soient posés dans l'ordre voulu
$Lignes = $Lignes | Sort-Object { "$($_.OU)".Trim() }, { [int]("0$($_.Ordre)".Trim()) }

$Stats = @{ GpoCreees = 0; Liens = 0; Ignores = 0; Erreurs = 0 }
Write-Log "Début du traitement : $($Lignes.Count) lignes dans $FichierGpo" -Level INFO
#endregion

#region --- Création et liaison -----------------------------------------------------------------
foreach ($L in $Lignes) {
    $Nom   = $L.Nom.Trim()
    $Cible = "$($L.Cible)".Trim()
    $DN    = ConvertTo-OuDN $L.OU
    $Ordre = 0; [void][int]::TryParse("$($L.Ordre)".Trim(), [ref]$Ordre)

    if ($Nom -eq 'Default Domain Policy') { Write-Log "Default Domain Policy ignorée (créée par Windows)" -Level INFO; $Stats.Ignores++; continue }

    # Contrôle du naming (naming-agrisky.md) : C_ pour ordinateur, U_ pour utilisateur
    $Statut = switch ($Cible) {
        'Ordinateur'  { 'UserSettingsDisabled' }
        'Utilisateur' { 'ComputerSettingsDisabled' }
        default       { $null }
    }
    if ($Cible -eq 'Ordinateur'  -and -not $Nom.StartsWith('C_')) { Write-Log "GPO $Nom : cible Ordinateur mais le nom ne commence pas par C_" -Level WARN }
    if ($Cible -eq 'Utilisateur' -and -not $Nom.StartsWith('U_')) { Write-Log "GPO $Nom : cible Utilisateur mais le nom ne commence pas par U_" -Level WARN }

    if (-not (Test-OuExiste $DN) -and -not $WhatIfPreference) {
        Write-Log "GPO $Nom ignorée : OU de liaison absente ($DN), lancer d'abord le script de structure AD" -Level ERROR; $Stats.Erreurs++; continue
    }

    # 1. Création
    $Gpo = Get-GpoParNom $Nom
    if ($Gpo) {
        Write-Log "GPO $Nom existe déjà" -Level INFO; $Stats.Ignores++
    }
    elseif ($PSCmdlet.ShouldProcess($Nom, 'Créer la GPO')) {
        try {
            $Gpo = New-GPO -Name $Nom -Comment "$($L.Description)".Trim()
            Write-Log "GPO $Nom créée" -Level SUCCESS; $Stats.GpoCreees++
            # 2. Partie inutile désactivée, uniquement à la création (un réglage manuel ultérieur est respecté)
            if ($Statut) { $Gpo.GpoStatus = $Statut; Write-Log "GPO $Nom : statut $Statut" -Level INFO }
        }
        catch { Write-Log "ECHEC création GPO $Nom : $($_.Exception.Message)" -Level ERROR; $Stats.Erreurs++; continue }
    }

    # 3. Liaison
    $LienExistant = $null
    if (Test-OuExiste $DN) {
        $LienExistant = (Get-GPInheritance -Target $DN).GpoLinks | Where-Object { $_.DisplayName -eq $Nom }
    }
    if ($LienExistant) { Write-Log "GPO $Nom déjà liée à $DN (ordre $($LienExistant.Order))" -Level INFO; continue }

    if ($PSCmdlet.ShouldProcess("$Nom -> $DN (ordre $Ordre)", 'Lier la GPO')) {
        try {
            New-GPLink -Name $Nom -Target $DN -LinkEnabled Yes | Out-Null
            $Stats.Liens++
            if ($Ordre -gt 0) {
                $NbLiens = @((Get-GPInheritance -Target $DN).GpoLinks).Count
                Set-GPLink -Name $Nom -Target $DN -Order ([Math]::Min($Ordre, $NbLiens)) | Out-Null
            }
            Write-Log "GPO $Nom liée à $DN" -Level SUCCESS
        }
        catch { Write-Log "ECHEC liaison GPO $Nom sur $DN : $($_.Exception.Message)" -Level ERROR; $Stats.Erreurs++ }
    }
}
#endregion

$Bilan = "Bilan - $($Stats.GpoCreees) GPO créée(s), $($Stats.Liens) lien(s) posé(s), " +
         "$($Stats.Ignores) déjà présente(s), $($Stats.Erreurs) erreur(s)"
Write-Log $Bilan -Level INFO
Write-Host $Bilan
