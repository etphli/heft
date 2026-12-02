use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use heft_core::recommend::{
    self, GitSafety, InUse, RecommendationOptions, RecommendationSnapshot,
    RecommendationState as CoreState,
};
use heft_core::rules::RuleSet;
use heft_core::scan::ScanTree;

use crate::scan::RustScanControl;
use crate::{
    BridgeError, FileIdentity, PathExplanation, Recommendation, RecommendationState, RuleSummary,
};

pub(crate) struct Recommendations {
    options: RecommendationOptions,
    disabled_rules: Vec<String>,
    rules: OnceLock<RuleSet>,
    assessment: OnceLock<Assessment>,
}

struct Assessment {
    snapshot: RecommendationSnapshot,
    colors: HashMap<PathBuf, u32>,
}

impl Recommendations {
    pub fn new(options: RecommendationOptions, disabled_rules: Vec<String>) -> Self {
        Self {
            options,
            disabled_rules,
            rules: OnceLock::new(),
            assessment: OnceLock::new(),
        }
    }

    pub fn colors(&self) -> Option<&HashMap<PathBuf, u32>> {
        self.assessment.get().map(|assessment| &assessment.colors)
    }

    pub fn refreshed(&self) -> Self {
        Self::new(self.options.clone(), self.disabled_rules.clone())
    }

    pub fn with_options(
        &self,
        disabled_rules: Vec<String>,
        ignored_paths: Vec<String>,
        allow_generic_builds: Option<bool>,
    ) -> Self {
        let mut options = self.options.clone();
        options.ignored_paths = ignored_paths.into_iter().map(PathBuf::from).collect();
        if let Some(allow) = allow_generic_builds {
            options.allow_generic_builds = allow;
        }
        Self::new(options, disabled_rules)
    }

    pub fn checked(&self, tree: &ScanTree, control: &RustScanControl) -> Result<Self, BridgeError> {
        control.check()?;
        let checked = self.refreshed();
        let result = recommend::recommendations_cancellable(
            tree,
            checked.rule_set(),
            &checked.options,
            &|| control.is_cancelled(),
        );
        control.check()?;
        let assessment = Assessment::new(result.map_err(BridgeError::failure)?);
        control.check()?;
        Ok(Self {
            assessment: OnceLock::from(assessment),
            ..checked
        })
    }

    fn rule_set(&self) -> &RuleSet {
        self.rules
            .get_or_init(|| load_rules(&self.options, &self.disabled_rules))
    }

    pub fn rule_errors(&self) -> Vec<String> {
        self.rule_set()
            .issues()
            .iter()
            .map(|issue| format!("{}: {}", issue.path.display(), issue.message))
            .collect()
    }

    pub fn rules(&self, tree: &ScanTree) -> Vec<RuleSummary> {
        let mut totals = HashMap::<&str, (u64, u64)>::new();
        for item in self.assess(tree).snapshot.items() {
            let (count, bytes) = totals.entry(&item.rule_id).or_default();
            *count += 1;
            *bytes = bytes.saturating_add(item.alloc_bytes);
        }
        self.rule_set()
            .rules()
            .iter()
            .map(|rule| {
                let (match_count, allocated_bytes) =
                    totals.get(rule.id.as_str()).copied().unwrap_or_default();
                RuleSummary {
                    id: rule.id.clone(),
                    name: rule.name.clone(),
                    category: rule.category.to_string(),
                    confidence: rule.confidence.to_string(),
                    match_count,
                    allocated_bytes,
                }
            })
            .collect()
    }

    pub fn items(&self, tree: &ScanTree) -> Vec<Recommendation> {
        self.assess(tree)
            .snapshot
            .items()
            .iter()
            .filter_map(recommendation_record)
            .collect()
    }

    pub fn explain(&self, path: &Path) -> PathExplanation {
        let explanation = recommend::explain_path(path, self.rule_set(), &self.options);
        PathExplanation {
            matched_rule_id: explanation.matched_rule_id,
            reasons: explanation.reasons,
        }
    }

    pub fn revalidate(&self, id: u64, extra_confirmed: bool) -> Result<(), BridgeError> {
        let assessment = self
            .assessment
            .get()
            .ok_or_else(|| BridgeError::failure(recommend::RevalidationError::NotInSnapshot))?;
        let rules = load_rules(&self.options, &self.disabled_rules);
        assessment
            .snapshot
            .revalidate(id, extra_confirmed, &rules)
            .map(|_| ())
            .map_err(BridgeError::failure)
    }

    fn assess(&self, tree: &ScanTree) -> &Assessment {
        self.assessment.get_or_init(|| {
            Assessment::new(recommend::recommendations(
                tree,
                self.rule_set(),
                &self.options,
            ))
        })
    }
}

impl Assessment {
    fn new(snapshot: RecommendationSnapshot) -> Self {
        let colors = snapshot
            .items()
            .iter()
            .map(|item| {
                let color = match item.state {
                    CoreState::Ready => 0,
                    CoreState::NeedsExtraConfirm | CoreState::Locked => 1,
                };
                (item.path.clone(), color)
            })
            .collect();
        Self { snapshot, colors }
    }
}

fn load_rules(options: &RecommendationOptions, disabled_rules: &[String]) -> RuleSet {
    let mut rules = RuleSet::load(&options.home);
    for id in disabled_rules {
        rules.disable(id);
    }
    rules
}

fn recommendation_record(item: &recommend::Recommendation) -> Option<Recommendation> {
    Some(Recommendation {
        id: item.id,
        path: item.path.to_str()?.to_owned(),
        rule_id: item.rule_id.clone(),
        category: item.category.to_string(),
        allocated_bytes: item.alloc_bytes,
        reclaim_estimate_bytes: item.reclaim_estimate_bytes,
        confidence: item.confidence.to_string(),
        rebuild_cost: item.rebuild_cost.to_string(),
        rebuild_hint: item.rebuild_hint.clone(),
        last_activity: item.last_activity,
        git: match item.git {
            GitSafety::NotARepo => "Not a repo",
            GitSafety::Clean => "Clean",
            GitSafety::DirtyElsewhere => "Dirty elsewhere",
            GitSafety::Dirty => "Dirty",
            GitSafety::Unpushed => "Unpushed",
            GitSafety::Unknown => "Git status unknown",
        }
        .into(),
        in_use: match item.in_use {
            InUse::NotInUse => "Not in use",
            InUse::InUse => "In use",
            InUse::Unknown => "Usage unknown",
            InUse::NotChecked => "Usage unchecked",
        }
        .into(),
        score: item.score,
        state: match item.state {
            CoreState::Ready => RecommendationState::Ready,
            CoreState::NeedsExtraConfirm => RecommendationState::NeedsExtraConfirm,
            CoreState::Locked => RecommendationState::Locked,
        },
        reasons: item.reasons.clone(),
        identity: FileIdentity {
            device: item.identity.device,
            inode: item.identity.inode,
        },
    })
}
