"""Checks of the decisions in refresh.py that need no network.

    python -m unittest discover infra/otp-refresh
"""

import datetime
import unittest

import refresh


def answer(legs=None, errors=None):
    return {"data": {"plan": {"routingErrors": [{"code": code} for code in errors or []],
                              "itineraries": [{"legs": legs}] if legs is not None else []}}}


WALK = {"mode": "WALK", "transitLeg": False, "route": None}
RED = {"mode": "SUBWAY", "transitLeg": True, "route": {"shortName": "Red"}}
UNNAMED = {"mode": "SUBWAY", "transitLeg": True, "route": {"shortName": ""}}


class Decisions(unittest.TestCase):
    def test_tag_names_the_feed_in_utc_and_the_recipe(self):
        self.assertEqual(refresh.feed_tag("Tue, 22 Dec 2026 23:22:27 GMT", "152e94f3"), "feed-20261222T232227Z-152e94f3")

    def test_same_feed_and_recipe_is_current_also_after_a_forced_rebuild(self):
        wanted = "feed-20261222T232227Z-aaaa1111"
        self.assertTrue(refresh.is_current(wanted, wanted))
        self.assertTrue(refresh.is_current(wanted + "-r20261224053000", wanted))

    def test_new_feed_or_new_recipe_is_not_current(self):
        self.assertFalse(refresh.is_current("feed-20261127T215729Z-aaaa1111", "feed-20261222T232227Z-aaaa1111"))
        self.assertFalse(refresh.is_current("feed-20261222T232227Z-152e94f3", "feed-20261222T232227Z-aaaa1111"))

    def test_days_until_the_end_of_the_schedule(self):
        today = datetime.date(2026, 12, 24)
        self.assertEqual(refresh.days_until("20270403", today), 100)
        self.assertEqual(refresh.days_until("20261212", today), -12)
        self.assertIsNone(refresh.days_until("unknown", today))

    def test_a_plan_with_a_named_transit_leg_passes(self):
        self.assertEqual(refresh.plan_problem(answer([WALK, RED, WALK])), "")

    def test_a_plan_outside_the_schedule_fails(self):
        self.assertIn("OUTSIDE_SERVICE_PERIOD", refresh.plan_problem(answer([WALK], errors=["OUTSIDE_SERVICE_PERIOD"])))

    def test_walking_alone_fails(self):
        self.assertEqual(refresh.plan_problem(answer([WALK])), "no itinerary uses transit")
        self.assertEqual(refresh.plan_problem(answer()), "no itinerary uses transit")

    def test_a_transit_leg_without_a_route_name_fails(self):
        self.assertIn("1 of 2 transit legs", refresh.plan_problem(answer([RED, UNNAMED])))

    def test_a_rejected_query_fails(self):
        self.assertIn("rejected", refresh.plan_problem({"errors": [{"message": "Unknown field"}]}))

    def test_old_images_go_but_not_the_newest_or_the_ones_in_use(self):
        tags = ["feed-20261127T215729Z", "feed-20261127T215729Z-152e94f3", "feed-20261203T210112Z-aaaa1111",
                "feed-20261217T215631Z-aaaa1111", "feed-20261222T232227Z-aaaa1111", "latest"]
        removed = refresh.tags_to_remove(tags, keep={"feed-20261127T215729Z-152e94f3"})
        self.assertEqual(removed, ["feed-20261127T215729Z"])


if __name__ == "__main__":
    unittest.main()
