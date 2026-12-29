use super::{History, HostSnapshot, entity_with_process, legacy_grouping_suggestions};
use crate::{
    COOCCURRENCE_SAMPLE_INTERVAL_TICKS, COOCCURRENCE_WINDOW_SAMPLES, GROUPING_PAIR_VISITS,
};
use aetower_model::EntitySnapshot;

fn tick(history: &mut History, entities: &[EntitySnapshot]) -> (Vec<Option<String>>, usize) {
    let mut current = entities.to_vec();
    GROUPING_PAIR_VISITS.set(0);
    let timestamp = u64::from(history.cooccurrence_tick + 1) * 2_000;
    history.update(timestamp, &HostSnapshot::default(), &mut current);
    let visits = GROUPING_PAIR_VISITS.get();
    let hints = current
        .into_iter()
        .map(|entity| entity.grouping_suggestion)
        .collect();
    (hints, visits)
}

fn pair(samples: u32, count: u32) -> (History, Vec<EntitySnapshot>) {
    let mut history = History::new();
    let a = history.intern_entity_id("a");
    let b = history.intern_entity_id("b");
    history.cooccurrence_sample_count = samples;
    history.cooccurrence.insert((a, b), count);
    let entities = vec![
        entity_with_process("a", "Alpha", 1, 1),
        entity_with_process("b", "Beta", 2, 1),
    ];
    (history, entities)
}

#[test]
fn stable_ticks_visit_each_pair_once_per_sample_across_all_three_graph_shapes() {
    for (size, first_index) in [(2u16, 0), (16, 0), (16, u16::MAX - 15)] {
        let mut history = History::new();
        history.next_entity_idx = first_index;
        history.cooccurrence_sample_count = 3;
        history.cooccurrence_tick = COOCCURRENCE_SAMPLE_INTERVAL_TICKS - 1;
        let mut entities = Vec::new();
        for i in 0..size {
            let id = format!("id-{i}");
            let index = history.intern_entity_id(&id);
            entities.push(entity_with_process(
                &id,
                &format!("name-{i}"),
                u32::from(i) + 1,
                1,
            ));
            for other in first_index..index {
                history.cooccurrence.insert((other, index), 3);
            }
        }
        let pairs = usize::from(size * (size - 1) / 2);
        for step in 0..=COOCCURRENCE_SAMPLE_INTERVAL_TICKS {
            entities.rotate_left(1);
            let (hints, visits) = tick(&mut history, &entities);
            let sampled = step.is_multiple_of(COOCCURRENCE_SAMPLE_INTERVAL_TICKS);
            assert_eq!(visits, if sampled { pairs } else { 0 });
            let expected = legacy_grouping_suggestions(&history, &entities);
            for (entity, hint) in entities.iter().zip(hints) {
                assert_eq!(hint.as_ref(), expected.get(&entity.entity_id));
            }
            assert_eq!(history.grouping_cache.len(), entities.len());
        }
    }
}

#[test]
fn last_duplicate_names_and_first_unhinted_ids_survive_cache_hits() {
    let (mut history, mut entities) = pair(3, 3);
    entities.push(entity_with_process("a", "Last", 3, 1));
    let (hints, visits) = tick(&mut history, &entities);
    assert_eq!(visits, 1);
    assert_eq!(
        hints[1].as_deref(),
        Some("Often runs alongside Last — consider grouping")
    );
    assert!(hints[0].is_some() && hints[2].is_none());
    entities[0].grouping_suggestion = Some("preexisting".into());
    let (hit, visits) = tick(&mut history, &entities);
    assert_eq!(visits, 0);
    assert_eq!(hit[0].as_deref(), Some("preexisting"));
    assert_eq!(hit[2], hints[0]);
    entities[2].display_name = "Renamed".into();
    let (renamed, visits) = tick(&mut history, &entities);
    assert_eq!(visits, 1);
    assert_eq!(
        renamed[1].as_deref(),
        Some("Often runs alongside Renamed — consider grouping")
    );
    entities[1].entity_id = "replacement".into();
    let (changed, visits) = tick(&mut history, &entities);
    assert_eq!(visits, 1);
    assert_eq!(changed, [Some("preexisting".into()), None, None]);
}

#[test]
fn negative_results_expire_on_pair_updates_and_active_set_changes() {
    let (mut history, entities) = pair(4, 3);
    history.cooccurrence_tick = COOCCURRENCE_SAMPLE_INTERVAL_TICKS - 3;
    assert_eq!(tick(&mut history, &entities), (vec![None, None], 1));
    assert_eq!(tick(&mut history, &entities), (vec![None, None], 0));
    let (hints, visits) = tick(&mut history, &entities);
    assert_eq!(visits, 1);
    assert!(hints.iter().all(Option::is_some));
    assert_eq!(tick(&mut history, &entities), (hints.clone(), 0));
    assert_eq!(tick(&mut history, &[]), (vec![], 0));
    assert!(history.grouping_cache.is_empty());
    assert_eq!(tick(&mut history, &entities), (hints, 1));
}

#[test]
fn compaction_and_reassigned_indices_drop_cached_hints() {
    let before = COOCCURRENCE_WINDOW_SAMPLES - 1;
    let (mut history, entities) = pair(before, before);
    history.cooccurrence_tick = COOCCURRENCE_SAMPLE_INTERVAL_TICKS - 1;
    let (hints, visits) = tick(&mut history, &entities);
    assert_eq!(visits, 1);
    assert!(hints.iter().all(Option::is_some));
    assert!(history.grouping_cache.is_empty());
    assert_eq!(tick(&mut history, &entities), (hints, 1));
    history.next_entity_idx = 0;
    history.intern_entity_id("reassigned");
    assert!(history.grouping_cache.is_empty());
    assert_eq!(tick(&mut history, &entities), (vec![None, None], 1));
}
